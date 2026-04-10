# Judge0: Isolate → Firecracker Migration Plan

## Architecture Overview

```
┌─────────────────────────────────────────────────────────────────────────────┐
│  CURRENT (isolate)                    TARGET (Firecracker)                  │
│                                                                             │
│  ┌──────────┐                         ┌──────────┐                         │
│  │ server   │ (container)             │ server   │ (container, unchanged)  │
│  │ Rails API│                         │ Rails API│                         │
│  └────┬─────┘                         └────┬─────┘                         │
│       │ Resque queue                       │ Resque queue                  │
│  ┌────▼─────┐                         ┌────▼─────┐                         │
│  │ worker   │ (container)             │ worker   │ (container + /dev/kvm) │
│  │ isolate  │ ← chroot sandbox        │ FC runner│                         │
│  │ --init   │                         │          │                         │
│  │ --run    │                         │  ┌──────────────────────┐          │
│  └──────────┘                         │  │ Firecracker MicroVM  │          │
│                                       │  │ ┌──────────────────┐ │          │
│                                       │  │ │ judge0-agent     │ │          │
│                                       │  │ │ compile → run    │ │          │
│                                       │  │ └──────────────────┘ │          │
│                                       │  └──────────────────────┘          │
│  ┌──────────┐                         ┌──────────┐                         │
│  │ redis    │ (container)             │ redis    │ (container, unchanged)  │
│  └──────────┘                         └──────────┘                         │
│  ┌──────────┐                         ┌──────────┐                         │
│  │ postgres │ (container)             │ postgres │ (container, unchanged)  │
│  └──────────┘                         └──────────┘                         │
└─────────────────────────────────────────────────────────────────────────────┘
```

**Key principle:** Redis, Postgres, and the Rails API server remain in containers.
Only the code execution sandbox changes from `isolate` to Firecracker MicroVMs.

---

## Phase 1: Abstraction Layer (Code Ready)

### What was built

| File | Purpose |
|------|---------|
| `app/services/sandbox_runner/base.rb` | Abstract interface for any sandbox backend |
| `app/services/sandbox_runner/isolate.rb` | Wraps existing `isolate` CLI into the new interface |
| `app/services/sandbox_runner/firecracker.rb` | Firecracker MicroVM backend |
| `app/jobs/sandbox_job.rb` | New job class that delegates to `SandboxRunner` |
| `app/helpers/isolate_runner.rb` | Updated to route to `SandboxJob` or `IsolateJob` based on `SANDBOX_BACKEND` |

### Config change

```bash
# judge0.conf
SANDBOX_BACKEND=isolate     # default — no behavior change
SANDBOX_BACKEND=firecracker # opt-in to MicroVMs
```

### How it works

```
IsolateRunner.perform_later(submission)
  └── SANDBOX_BACKEND == "isolate"?
        ├── YES → IsolateJob (existing, unchanged)
        └── NO  → SandboxJob
                    └── SandboxRunner::Firecracker.new(submission)
                          ├── start Firecracker VM
                          ├── send files via vsock
                          ├── compile via vsock
                          ├── run via vsock
                          ├── collect stdout/stderr/metadata
                          └── shutdown VM
```

**Zero breaking changes.** If `SANDBOX_BACKEND` is unset or `isolate`, the system
behaves exactly as before. The original `IsolateJob` is untouched.

---

## Phase 2: Firecracker Infrastructure

### 2a. Guest Agent

| File | Purpose |
|------|---------|
| `firecracker/guest-agent/main.go` | Go binary that runs as PID 1 (init) inside the VM |
| `firecracker/guest-agent/go.mod` | Go module definition |
| `firecracker/guest-agent/build-agent.sh` | Cross-compile script |

Build:
```bash
cd firecracker/guest-agent
./build-agent.sh
# Output: judge0-agent (static linux/amd64 binary)
```

### 2b. Rootfs Images

| File | Purpose |
|------|---------|
| `firecracker/rootfs/build-rootfs.sh` | Builds ext4 rootfs from Docker images |
| `firecracker/rootfs/init.sh` | Init script baked into every rootfs |
| `firecracker/rootfs/Dockerfile.base` | Minimal rootfs (bash, coreutils) |
| `firecracker/rootfs/Dockerfile.gcc` | C/C++/Assembly compilers |
| `firecracker/rootfs/Dockerfile.python` | Python 2 & 3 |
| `firecracker/rootfs/Dockerfile.jvm` | Java/JVM languages |

Build rootfs images:
```bash
cd firecracker/rootfs
./build-rootfs.sh gcc 1024      # 1GB image with GCC toolchains
./build-rootfs.sh python 768    # 768MB image with Python
./build-rootfs.sh jvm 1536      # 1.5GB image with JVM
./build-rootfs.sh all 4096      # 4GB image with everything (fallback)
```

### 2c. Worker Container

| File | Purpose |
|------|---------|
| `Dockerfile.firecracker` | Worker image with Firecracker binary + kernel |
| `docker-compose.firecracker.yml` | Full deployment with /dev/kvm passthrough |

---

## Phase 3: Migration Steps

### Step 1 — Build guest agent
```bash
cd firecracker/guest-agent
./build-agent.sh
```

### Step 2 — Build rootfs images
```bash
cd firecracker/rootfs
./build-rootfs.sh base 512
./build-rootfs.sh gcc 1024
./build-rootfs.sh python 768
./build-rootfs.sh jvm 1536
```

### Step 3 — Build worker container
```bash
docker build -f Dockerfile.firecracker -t judge0/judge0:firecracker .
```

### Step 4 — Test with single language
```bash
# Deploy with Firecracker but only 1 worker
SANDBOX_BACKEND=firecracker COUNT=1 docker compose -f docker-compose.firecracker.yml up
```

### Step 5 — Validate
- Submit a C program → should compile and run inside MicroVM
- Submit a Python program → should run inside MicroVM
- Check that time/memory metrics are accurate
- Verify callbacks still work
- Run the existing test suite

### Step 6 — Gradual rollout
- Run both `isolate` and `firecracker` workers side by side
- Route a percentage of submissions to Firecracker
- Monitor for errors, compare execution times

### Step 7 — Full cutover
```bash
# judge0.conf
SANDBOX_BACKEND=firecracker
```

---

## Host Requirements (Firecracker workers)

| Requirement | Details |
|-------------|---------|
| **KVM access** | Host must have `/dev/kvm`. Bare metal or nested virt enabled. |
| **Linux kernel** | Host kernel ≥ 4.14 |
| **CPU** | Intel VT-x or AMD-V |
| **Storage** | ~5GB per rootfs image, tmpfs for VM workdirs |
| **Cloud** | AWS `.metal` instances, GCP with nested virt, Azure Dv3/Ev3 |

**Note:** Firecracker does NOT work inside Docker Desktop on macOS/Windows.
The worker container must run on a Linux host with real KVM.

---

## Language → Rootfs Mapping

| Rootfs | Languages | Size |
|--------|-----------|------|
| `gcc` | C (48-50), C++ (52-54), Assembly (45) | ~1GB |
| `python` | Python 2 (70), Python 3 (71) | ~768MB |
| `jvm` | Java (62) | ~1.5GB |
| `all` | Everything else (fallback) | ~4GB |

Add more Dockerfiles as needed: `Dockerfile.rust`, `Dockerfile.nodejs`, etc.
Update `LANGUAGE_ROOTFS_MAP` in `sandbox_runner/firecracker.rb`.

---

## Communication Protocol (Host ↔ Guest)

```
Host (Ruby)                              Guest (Go agent)
    │                                        │
    │── vsock connect CID=3 port=5000 ──────▶│
    │                                        │
    │── {"action":"ping"} ──────────────────▶│
    │◀── {"status":"ok"} ───────────────────│
    │                                        │
    │── {"action":"stage","payload":{...}} ─▶│
    │◀── {"status":"ok"} ───────────────────│
    │                                        │
    │── {"action":"compile","payload":{...}}▶│
    │◀── {"status":"success"} ──────────────│
    │                                        │
    │── {"action":"run","payload":{...}} ───▶│
    │◀── {"stdout":...,"metadata":{...}} ───│
    │                                        │
    │── {"action":"shutdown"} ──────────────▶│
    │                                    VM dies
```

---

## Files Changed/Created Summary

### New files
```
app/services/sandbox_runner/base.rb         # Abstract sandbox interface
app/services/sandbox_runner/isolate.rb      # Isolate backend (wraps existing)
app/services/sandbox_runner/firecracker.rb  # Firecracker backend
app/jobs/sandbox_job.rb                     # Backend-agnostic job
firecracker/guest-agent/main.go             # Guest VM agent
firecracker/guest-agent/go.mod              # Go module
firecracker/guest-agent/build-agent.sh      # Build script
firecracker/rootfs/build-rootfs.sh          # Rootfs builder
firecracker/rootfs/init.sh                  # VM init script
firecracker/rootfs/Dockerfile.base          # Base rootfs
firecracker/rootfs/Dockerfile.gcc           # C/C++ rootfs
firecracker/rootfs/Dockerfile.python        # Python rootfs
firecracker/rootfs/Dockerfile.jvm           # JVM rootfs
docker-compose.firecracker.yml             # Firecracker deployment
Dockerfile.firecracker                     # Worker image
```

### Modified files
```
app/helpers/isolate_runner.rb              # Added job_class routing
judge0.conf                                # Added SANDBOX_BACKEND option
scripts/load-config                        # Export SANDBOX_BACKEND default
```

### Unchanged files
```
app/jobs/isolate_job.rb                    # Preserved as-is (fallback)
docker-compose.yml                         # Original deployment untouched
Dockerfile                                 # Original image untouched
```

---

## Phase 5: Cleanup & Deprecation (Post-Migration)

Once the transition to the Firecracker MicroVM architecture is complete and fully stabilized, several legacy files related specifically to the old `isolate` sandbox implementation can be safely removed or deprecated:

### Files to Remove
```
app/services/sandbox_runner/isolate.rb     # Legacy wrapper around isolate CLI
app/jobs/isolate_job.rb                    # The original job hardcoded for isolate
```

### Configuration & Docker Removals
- `Dockerfile`: We can transition solely to `Dockerfile.firecracker` acting as the main build artifact and drop compiling `isolate` inside it.
- `docker-compose.yml`: We can use `docker-compose.firecracker.yml` as the primary compose file instead of needing two separate setups.
- Remove `isolate` compilation dependencies from the base container images since the core application no longer requires them.

---

## Phase 4: Real-World Implementation & Issue Resolution

During the actual deployment and end-to-end (E2E) testing of the Firecracker infrastructure, several critical deviations from the original plan were encountered and resolved.

### 1. Agent Migration (Go → Python)
**Issue:** The initial `vjudge-agent` was written in Go. However, Go's standard library (`net.FileListener`) does not natively support `AF_VSOCK` out of the box without complex CGO integrations.  
**Resolution:** The guest agent was completely rewritten in Python 2.7 natively included in the worker rootfs environment. The `firecracker/guest-agent/vjudge-agent.py` script utilizes raw `ctypes` to bind to `AF_VSOCK` sockets directly and manage the execution.

### 2. Kernel Incompatibilities
**Issue:** The default quickstart kernels (`vmlinux-5.10.bin`) triggered `probe of virtio0 failed with error -22` because they only supported legacy virtio architectures.  
**Resolution:** Replaced the target kernel in `Dockerfile.firecracker` with the Firecracker CI `v1.12` build (`vmlinux-5.10.233-no-acpi`), which supports modern virtio, MMIO CMDLINE_DEVICES, and built-in vsock drivers natively.

### 3. Server/Worker Mismatches
**Issue:** Local tests with VS Code REST Client failed with "Connection Rejected", and worker communication stalled unexpectedly.  
**Resolution:** By default, `judge0.conf` leaves `SECRET_KEY_BASE` blank, causing the Rails server and Resque workers to generate independent, random keys on boot. If the keys mismatch, jobs are unprocessable. We explicitly defined `SECRET_KEY_BASE` in `judge0.conf` to unify the infrastructure.

### 4. Firecracker Vsock `CONNECT` Protocol
**Issue:** When the host Ruby runner (`firecracker.rb`) connects to the vsock socket, Firecracker immediately responds with an initialization string `OK <port>\n`. The Ruby client was writing raw JSON directly into the socket before reading this initiation string, corrupting the JSON payload for the guest agent.  
**Resolution:** Added `sock.gets` prior to sending payloads in `firecracker.rb` to consume the `OK` handshake packet cleanly.

### 5. Proper Process Time Limit (TLE) Signaling
**Issue:** Infinite loops submitted to the API originally returned `Runtime Error (NZEC)` instead of `Time Limit Exceeded`. Python aggressively captures `SIGXCPU` and ignores it internally, waiting for the hard `SIGKILL`.  
**Resolution:** Inside `vjudge-agent.py`:
- Configured `RLIMIT_CPU` soft limits to fire 1 second *before* hard limits.
- Explicitly reset Python's signal handler (`signal.signal(signal.SIGXCPU, signal.SIG_DFL)`) inside the `preexec_fn` layer so the child process intercepts and correctly terminates due to CPU violation rather than generalized Kernel killing.

### 6. Bad Request Handling (ParseError)
**Issue:** Sending malformed JSON to the API inherently triggered a 500 FATAL `ActionDispatch::Http::Parameters::ParseError`, causing the Puma worker thread to visibly crash on bad client input.  
**Resolution:** Added a global `rescue_from` hook in `app/controllers/sessions_controller.rb` to gracefully catch malformed JSON parameters and return a standard `400 Bad Request`.

### 7. Ext4 Safe Editing
**Issue:** Rebuilding large (~1GB) Docker containers solely to patch a 200-line Python agent (`vjudge-agent.py`) inside the `<lang>.ext4` filesystem takes minutes and slows iterative debugging.  
**Resolution:** Mastered loopback mounting via ephemeral privileged containers to inject agents live:  
```bash
docker run --rm -v "${PWD}/...:/images" --privileged ubuntu:22.04 bash -c \
  "mount -o rw /images/rootfs-python.ext4 /mnt/rootfs && cp /tmp/vjudge-agent.py /mnt/rootfs/... && umount /mnt/rootfs"
```
