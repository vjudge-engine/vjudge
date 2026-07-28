# Execution Flow: API to Firecracker MicroVM

For a visual walkthrough, open [docs/firecracker-flow-animated.html](./firecracker-flow-animated.html) in a browser.

This document outlines the step-by-step lifecycle of a code submission, from the initial API request to its secure execution inside a Firecracker MicroVM using the **snapshot/restore** architecture.

## System Architecture Diagram

```mermaid
sequenceDiagram
    participant Client
    participant API as VJudge Server (Rails)
    participant DB as Postgres
    participant Redis as Redis Queue
    participant Worker as VJudge Worker (Resque)
    participant Runner as Firecracker Runner (Ruby)
    participant FC as Firecracker Process
    participant VM as MicroVM (Guest OS)
    participant Agent as Go Guest Agent

    Note over Worker,Agent: ONE TIME — Warmup (per language group at startup)
    rect rgb(255, 245, 200)
        Worker->>Runner: create_snapshot("gcc")
        Runner->>FC: Spawn firecracker (cold boot)
        FC->>VM: Boot kernel + mount rootfs
        VM->>Agent: /init → /usr/local/bin/vjudge-agent (PID 1)
        Runner->>Agent: ping (via vsock CID=3:5000)
        Agent-->>Runner: {"status": "ok"}
        Runner->>FC: PATCH /vm {state: "Paused"}
        Runner->>FC: PUT /snapshot/create {state.snap, memory.snap}
        Runner->>FC: KILL → cleanup workdir
        Note right of Runner: Saved: snap_dir/{state.snap, memory.snap, rootfs.ext4}
    end

    Note over Client,Agent: PER SUBMISSION — Fast Path (~150ms restore)
    Client->>API: POST /submissions {source_code, language_id}
    API->>DB: Create Submission (status: In Queue)
    API->>Redis: Enqueue SandboxJob(submission_id)
    API-->>Client: Return Submission Token

    Redis-->>Worker: Pop SandboxJob
    Worker->>DB: Update status → "Processing"
    Worker->>Runner: Initialize SandboxRunner::Firecracker

    rect rgb(200, 220, 240)
        Note right of Runner: Snapshot Restore
        Runner->>Runner: Acquire GROUP_MUTEX[lang_group]
        Runner->>Runner: Resolve rootfs group (gcc/python/node/jvm/all)
        Runner->>FC: Spawn firecracker --api-sock vm_workdir/fc.sock
        Runner->>FC: PUT /snapshot/load {state.snap, memory.snap, resume_vm: true}
        FC->>VM: Restore frozen VM state (~150ms)
        VM->>Agent: Agent resumes at vsock accept() loop
        Runner->>Agent: ping (verify agent alive)
        Agent-->>Runner: {"status": "ok"}
    end

    rect rgb(220, 240, 220)
        Note left of Runner: Secure Execution via Vsock
        Runner->>Agent: {"action": "reset"}
        Agent->>VM: rm -rf /sandbox && mkdir /sandbox

        Runner->>Agent: {"action": "stage", files: {source, stdin...}}
        Agent->>VM: Write files to /sandbox

        Runner->>Agent: {"action": "compile", command: "gcc ..."}
        Agent->>VM: fork/exec compiler with RLIMIT_CPU
        Agent-->>Runner: {"status": "success"}

        Runner->>Agent: {"action": "run", limits: {cpu, wall, memory...}}
        Agent->>VM: fork/exec binary with RLIMITs + wall timeout thread
        Agent-->>Runner: {stdout, stderr, metadata: {status, time, exitcode}}
    end

    rect rgb(240, 200, 200)
        Note right of Runner: Teardown
        Runner->>Agent: {"action": "shutdown"}
        Agent->>VM: sys.exit(0) → kernel panic → VM halts
        FC-->>Runner: Process exits
        Runner->>Runner: rm -rf vm_workdir
        Runner->>Runner: Release GROUP_MUTEX[lang_group]
    end

    Runner-->>Worker: Return Execution Result
    Worker->>DB: Update Submission (status, time, memory, stdout, stderr)
    Worker->>Client: Fire callback/webhook (if configured)
```

## Snapshot/Restore Architecture

### Overview

Instead of cold-booting a fresh MicroVM for every submission (~8 seconds), VJudge **pre-warms snapshots** at worker startup and **restores** them per submission (~150ms). This is 50x faster.

```
┌─ WARMUP (once per language group) ─────────────────────────────────────┐
│                                                                         │
│  Cold-boot VM → wait for agent → PAUSE VM → snapshot to disk → stop   │
│  Groups: gcc | beam | scripting | python | node | jvm | all (~8s each) │
│                                                                         │
│  Saved to /tmp/firecracker-snapshots/{group}/                          │
│  ├── state.snap      (VM state: CPU registers, device state)            │
│  ├── memory.snap     (VM RAM dump)                                      │
│  └── rootfs.ext4     (filesystem image, path baked into state.snap)     │
│                                                                         │
└─────────────────────────────────────────────────────────────────────────┘

┌─ PER SUBMISSION (fast path) ───────────────────────────────────────────┐
│                                                                         │
│  1. Acquire GROUP_MUTEX[lang_group]                                    │
│  2. Spawn firecracker process                                          │
│  3. PUT /snapshot/load → restore frozen VM (~150ms)                    │
│  4. Vsock connect → reset → stage → compile → run → collect           │
│  5. Shutdown VM → cleanup workdir                                      │
│  6. Release GROUP_MUTEX                                                │
│                                                                         │
│  Ephemeral workdir: /tmp/firecracker-vms/vm-{id}-{hex}/               │
│  ├── firecracker.sock   (Firecracker API socket)                       │
│  ├── fc.log             (Firecracker stdout)                           │
│  └── fc.err             (Firecracker stderr)                           │
│                                                                         │
└─────────────────────────────────────────────────────────────────────────┘
```

### Why GROUP_MUTEX?

Firecracker bakes the `vsock.sock` UDS path into `state.snap` at snapshot creation time. After `/snapshot/load`, the restored VM binds to `snap_dir/vsock.sock` — this path **cannot be remapped**. Only one restored VM per language group can be alive at a time, so restores are serialized with a per-group mutex. Since restore + execution completes in milliseconds to seconds, queuing is negligible.

### Cold-Boot Fallback

If a snapshot doesn't exist (e.g., pre-warm hasn't run yet), the runner falls back to the original cold-boot path automatically:

1. Copy rootfs image to ephemeral workdir
2. Configure Firecracker via Machine API (kernel, drive, vsock, machine-config)
3. Boot the VM from scratch (~50–100ms kernel boot + agent startup)

No configuration change is needed — the fallback is transparent.

## Step-by-Step Execution Logic

### 1. Request Ingestion (Rails API)

1. Client sends `POST /submissions` with `source_code` and `language_id`.
2. Puma web server validates the input.
3. Submission saved to PostgreSQL with status `In Queue`.
4. `SandboxJob` pushed to Redis queue with the submission ID.
5. Submission token returned to the client.

### 2. Job Scheduling (Resque Worker)

1. Worker container polls Redis for new jobs.
2. Dequeues `SandboxJob`, marks submission as `Processing`.
3. Initializes `SandboxRunner::Firecracker`.

### 3. Language Group Resolution

The runner maps `language_id` to a rootfs group via `LANGUAGE_ROOTFS_MAP`:

| Group | Language IDs | Rootfs Image |
|-------|-------------|--------------|
| `gcc` | 45, 48–50, 52–54, 59 | `rootfs-gcc.ext4` (~1GB) |
| `beam` | 57, 58 | `rootfs-beam.ext4` (~1GB) |
| `scripting` | 46, 64, 68, 72, 82, 85 | `rootfs-scripting.ext4` (~768MB) |
| `python` | 70, 71 | `rootfs-python.ext4` (~768MB) |
| `node` | 63, 74 | `rootfs-node.ext4` (~768MB) |
| `jvm` | 62 | `rootfs-jvm.ext4` (~1.5GB) |
| `all` | fallback/native runtimes not otherwise mapped | `rootfs-all.ext4` (~1.5GB) |

### 4. VM Provisioning (Snapshot Restore)

If a snapshot exists for the resolved group:

1. **Acquire mutex** — `GROUP_MUTEXES[group].mon_enter`
2. **Remove stale vsock socket** — `FileUtils.rm_f(snap_dir/vsock.sock)`
3. **Spawn Firecracker** — `firecracker --api-sock vm_workdir/firecracker.sock`
4. **Wait for API socket** — poll until `firecracker.sock` appears (5s timeout)
5. **Load snapshot** — `PUT /snapshot/load` with `state.snap`, `memory.snap`, `resume_vm: true`
6. **Agent reconnect** — the restored agent resumes at its `accept()` loop; host sends `ping` to verify (10s timeout)

### 5. Secure Execution Protocol (Vsock)

Host and guest communicate over `AF_VSOCK` (CID=3, port 5000) using length-prefixed JSON:

```
Host                                    Guest Agent
  │─── "<length>\n<json>" ───────────────▶│
  │◀── "<length>\n<json>" ────────────────│
```

**Actions in order:**

1. **`reset`** — Clear `/sandbox` directory (critical for restored VMs that carry state from snapshot creation)
2. **`stage`** — Write source code, stdin, and additional files (base64-encoded) to `/sandbox`
3. **`compile`** (if needed) — Run compiler command with `RLIMIT_CPU` (soft = limit+1s, hard = limit+2s). On failure, submission gets status `Compilation Error` and execution stops.
4. **`run`** — Execute the binary/script with resource limits:
   - `RLIMIT_CPU` — CPU time (soft fires SIGXCPU, hard fires SIGKILL)
   - `RLIMIT_FSIZE` — Max output file size (fires SIGXFSZ)
   - Wall timeout via Python `threading.Thread.join(wall_limit)` → `proc.kill()` if exceeded
   - `SIG_DFL` restored for `SIGXCPU` so the process dies with a traceable signal

**Status determination by the agent:**

| Exit condition | Agent status |
|---------------|-------------|
| `returncode == 0` | `OK` |
| `SIGXCPU` (signal 24) | `TO` (Time Limit Exceeded) |
| `SIGKILL` near CPU limit | `TO` |
| `SIGXFSZ` (signal 25) | `OL` (Output Limit) |
| `SIGSEGV` (signal 11) | `SG` (Signal) |
| Other signal | `SG` |
| `returncode > 0` | `RE` (Runtime Error) |
| Wall timeout | `TO` |

**Host-side reclassification** (in `read_metadata`): If guest returns `RE` but elapsed time ≥ 90% of `cpu_time_limit`, reclassify to `TO`. This handles the case where the shell exits non-zero from RLIMIT_CPU rather than the child receiving SIGXCPU directly.

### 6. Sandbox Teardown

1. Host sends `{"action": "shutdown"}`.
2. Agent calls `sys.exit(0)` → kernel panic → Firecracker VM process exits.
3. Host sends `SIGTERM` to Firecracker PID, `Process.wait`.
4. `rm -rf vm_workdir` (ephemeral sockets and logs).
5. **Release `GROUP_MUTEX`** via `@group_mutex.mon_exit` (in `ensure` block — always runs, even on error).

### 7. Result Storage

1. Worker parses guest output and maps to final status (Accepted, Wrong Answer, TLE, Runtime Error, etc.).
2. Metrics committed to PostgreSQL: `status`, `time`, `wall_time`, `memory`, `stdout`, `stderr`, `exit_code`, `exit_signal`.
3. Callbacks/webhooks fired if `callback_url` was provided.

## Storage Layout

```
/tmp/firecracker-snapshots/ (tmpfs 32GB — persistent across submissions)
├── gcc/
│   ├── state.snap        VM state (CPU, registers, devices)
│   ├── memory.snap       VM RAM dump
│   ├── rootfs.ext4       Filesystem (path baked into state.snap)
│   └── vsock.sock        Bound by Firecracker on restore (ephemeral)
├── python/
├── node/
├── jvm/
└── all/

/tmp/firecracker-vms/ (tmpfs 8GB — ephemeral per submission)
└── vm-{submission_id}-{hex}/
    ├── firecracker.sock  Firecracker API socket
    ├── fc.log            Firecracker stdout
    └── fc.err            Firecracker stderr

/opt/firecracker/rootfs/ (mounted read-only from host)
├── rootfs-base.ext4
├── rootfs-gcc.ext4
├── rootfs-python.ext4
├── rootfs-node.ext4
├── rootfs-jvm.ext4
└── rootfs-all.ext4

/opt/firecracker/kernels/
└── vmlinux.bin           Linux 5.10.233 (vsock/virtio support, downloaded by Dockerfile.firecracker)
```

## Snapshot Path Invariant

**Critical:** Firecracker bakes absolute filesystem paths into `state.snap`. The rootfs path (`snap_dir/rootfs.ext4`) and vsock socket path (`snap_dir/vsock.sock`) recorded at snapshot creation time **must exist at exactly the same paths** during restore. Moving these files will cause restore to fail.

This is why:
- `rootfs.ext4` is copied into `snap_dir/` (not `vm_workdir/`) during snapshot creation
- `vsock.sock` lives in `snap_dir/` (not `vm_workdir/`)
- `GROUP_MUTEX` serializes access since multiple VMs can't bind the same `vsock.sock`

## Performance: Snapshot Restore vs Cold Boot

| Metric | Cold Boot | Snapshot Restore |
|--------|----------|-----------------|
| VM ready | ~8 seconds | ~150ms |
| Kernel boot | ~50–100ms | Skipped (restored) |
| Agent startup | ~500ms (Python) | Skipped (resumed at accept) |
| Total overhead | ~8s + execution | ~150ms + execution |

## Security: Firecracker vs Containers

| Property | Containers (isolate) | Firecracker MicroVMs |
|----------|---------------------|---------------------|
| Kernel isolation | Shared host kernel | Dedicated guest kernel (KVM) |
| Kernel zero-day impact | Full host compromise | Contained to VM |
| Memory overhead | N/A | ~5MB per VM |
| Network stack | veth pairs + bridge | No network — vsock only |
| Storage | Monolithic image | Per-language rootfs (~768MB–4GB) |
| Boot time | N/A (chroot) | ~150ms (snapshot restore) |