# VJudge

An advanced, open-source online code execution system built on [Judge0](https://github.com/judge0/judge0). VJudge extends Judge0 with **Firecracker MicroVM** support for hardware-level sandboxing while maintaining full API compatibility.

Designed for competitive programming platforms, e-learning systems, candidate assessments, and online code editors.

## Key Features

- **46 programming languages** — C, C++, Java, Python, JavaScript, Rust, Go, and many more
- **Firecracker MicroVM isolation** — hardware-level security via KVM (replaces isolate)
- **100% Judge0 API compatible** — drop-in replacement
- **Batch submissions** — create and fetch up to 20 submissions at once
- **Synchronous wait** — optionally wait for result on submission create
- **Webhook callbacks** — get notified when submissions finish
- **Authentication & authorization** — token-based access control with IP filtering
- **Multi-file submissions** — support for project-style code execution

## Tech Stack

| Component | Technology |
|-----------|-----------|
| Web Framework | Ruby on Rails 6.1 |
| Database | PostgreSQL 16.2 |
| Cache / Queue | Redis 7.2.4 |
| Job Processor | Resque |
| Sandbox | Firecracker MicroVM / Isolate |
| Container | Docker |

## Quick Start

### Production (Firecracker)

```bash
docker-compose up -d
```

This starts four services:
- **server** — Rails API on port `2358`
- **worker** — Resque job processor with Firecracker (requires `/dev/kvm`)
- **db** — PostgreSQL
- **redis** — Redis

> **Note:** Firecracker requires a Linux host with KVM support. It does **not** work on Docker Desktop (macOS/Windows).

### Development

```bash
docker-compose -f docker-compose.dev.yml up -d
```

Mounts the source code as a volume and exposes:
- Port `2358` — API
- Port `3001` — Documentation server

### Building Images

```bash
# Production image
docker build -t akanoob/vjudge:latest --target production .

# Firecracker worker image
docker build -t akanoob/vjudge:firecracker -f Dockerfile.firecracker .
```

## Submission Statuses

| ID | Status |
|----|--------|
| 1 | In Queue |
| 2 | Processing |
| 3 | Accepted |
| 4 | Wrong Answer |
| 5 | Time Limit Exceeded |
| 6 | Compilation Error |
| 7–12 | Runtime Errors (SIGSEGV, SIGXFSZ, SIGFPE, SIGABRT, NZEC, Other) |
| 13 | Internal Error |
| 14 | Exec Format Error |

## Configuration

All configuration is in [`vjudge.conf`](vjudge.conf). Key settings:

| Variable | Default | Description |
|----------|---------|-------------|
| `ENABLE_WAIT_RESULT` | `true` | Allow synchronous wait on submission create |
| `ENABLE_COMPILER_OPTIONS` | `true` | Allow custom compiler options |
| `ENABLE_COMMAND_LINE_ARGUMENTS` | `true` | Allow custom command line arguments |
| `ENABLE_SUBMISSION_DELETE` | `false` | Allow submission deletion |
| `ENABLE_BATCHED_SUBMISSIONS` | `true` | Allow batch operations |
| `MAX_SUBMISSION_BATCH_SIZE` | `20` | Max submissions per batch |
| `ENABLE_CALLBACKS` | `true` | Allow webhook callbacks |
| `MAINTENANCE_MODE` | `false` | Block new submissions |
| `SANDBOX_BACKEND` | `firecracker` | Sandbox backend (`firecracker` or `isolate`) |

## Architecture

```
Client → Rails API (Puma) → Redis Queue → Resque Worker → Firecracker MicroVM
                ↓                                              ↓
           PostgreSQL                                    Guest Agent (vsock)
                                                              ↓
                                                     Compile → Run → Collect
```

1. Client submits code via the API
2. Submission is saved to PostgreSQL and enqueued to Redis
3. Resque worker picks up the job and spawns a Firecracker MicroVM
4. Guest agent inside the VM compiles and runs the code with resource limits
5. Results (stdout, stderr, time, memory) are collected via vsock and stored
6. Optional webhook callback is fired

## Firecracker Requirements

- Linux host with KVM support (`/dev/kvm`)
- CPU with VT-x or AMD-V
- Bare metal or nested virtualization enabled

### Building Rootfs Images

Firecracker rootfs images are **not included in the repository** (they are large binary files). You must build them locally on a Linux host:

```bash
# Build all rootfs images at once
cd firecracker/rootfs
sudo ./build-all-rootfs.sh
```

Or build individual language groups:

```bash
cd firecracker/rootfs
sudo ./build-rootfs.sh base   512    # Base image (~512MB)
sudo ./build-rootfs.sh python 768    # Python 2 & 3 (~768MB)
sudo ./build-rootfs.sh node   768    # Node.js (~768MB)
sudo ./build-rootfs.sh gcc    1024   # C/C++/Assembly (~1GB)
sudo ./build-rootfs.sh jvm    1536   # Java (~1.5GB)
sudo ./build-rootfs.sh all    4096   # All languages (~4GB)
```

The built images will be placed in `firecracker/images/`. You also need a vsock-enabled Linux kernel binary (`vmlinux-5.10.bin`) in the same directory.

## Security

See [SECURITY.md](SECURITY.md) for the security policy and vulnerability reporting.

Report vulnerabilities via GitHub or email at codingdud@gmail.com.

## License

[GNU General Public License v3.0](LICENSE)