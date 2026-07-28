# VJudge Docker Architecture

This document explains every Docker image, how they are built, what runs inside
them, and the extra steps that were added to make Firecracker MicroVM execution
work end-to-end.

---

## Image Overview

```
judge0/compilers:1.4.0          (Docker Hub - upstream, read-only)
  │
  └─► Dockerfile ──► akanoob/vjudge:latest   (server image, pushed to Hub)
                        │
                        └─► Dockerfile.firecracker ──► akanoob/vjudge:firecracker
                                                        (worker image, built locally)
```

| Image | Tag | Built From | Purpose |
|-------|-----|------------|---------|
| `judge0/compilers:1.4.0` | — | Upstream | Base OS + all compilers (GCC, Python, JVM, etc.) on Debian Buster |
| `akanoob/vjudge` | `latest` | `Dockerfile` | Rails API server (Puma) + all compilers. Pushed to Docker Hub. |
| `akanoob/vjudge` | `firecracker` | `Dockerfile.firecracker` | Worker: layers Firecracker binary + kernel + app code on top of `:latest`. Built locally by `docker-compose up --build`. |

---

## Dockerfile (Server Image — `akanoob/vjudge:latest`)

```
FROM judge0/compilers:1.4.0
```

### What happens step by step

1. **Base**: Starts from `judge0/compilers:1.4.0` which contains ~40 compilers/
   interpreters (GCC 7/8/9, Python 2.7/3.8, Node 12, Ruby 2.7, Go, Rust, etc.)
   on Debian Buster.

2. **System packages**: Installs `cron`, `libpq-dev` (PostgreSQL client lib),
   and `sudo`.

3. **Ruby tooling**: Installs Bundler 2.1.4 and Aglio (API doc generator).

4. **App code**: Copies `Gemfile`, runs `bundle install` in production mode,
   then copies the entire Rails app into `/api`.

5. **Cron jobs**: Installs cron schedules from `cron/` directory.

6. **User**: Creates a non-root `judge0` user (UID 1000) with passwordless sudo.
   All runtime processes run as this user.

7. **Entrypoint**: `docker-entrypoint.sh` starts cron, then execs the CMD.

8. **CMD**: `/api/scripts/server` — sources `load-config`, runs DB migrations,
   starts Puma on port 2358.

### Why the user is still called `judge0`

The base image `judge0/compilers:1.4.0` and many scripts reference this user.
Renaming it would require rebuilding the base image, which is blocked by Debian
Buster's EOL repositories. The user name is internal and does not affect the
external API.

---

## Dockerfile.firecracker (Worker Image — `akanoob/vjudge:firecracker`)

```
FROM akanoob/vjudge:latest
```

### What happens step by step

1. **Base**: Starts from our server image which already has Ruby, Rails, and all
   compilers.

2. **Firecracker binary**: Auto-detects the latest Firecracker release from
   GitHub, downloads the `x86_64` tarball, extracts `firecracker` to
   `/usr/local/bin/firecracker`.

3. **Kernel**: Downloads a CI-built Linux kernel (`vmlinux-5.10.233-no-acpi`)
   to `/opt/firecracker/kernels/vmlinux.bin`.

   > **CRITICAL**: Must use CI kernels (not quickstart kernels). Firecracker
   > v1.7+ uses virtio 1.0 (modern) MMIO devices. Quickstart kernels are built
   > for virtio legacy and will fail with `"probe of virtio0 failed with error
   > -22"`. The CI v1.12 kernel has modern virtio + MMIO + vsock built-in.

4. **VM workdir**: Creates `/tmp/firecracker-vms` owned by the `judge0` user.
   Each submission gets a subdirectory here with its own rootfs copy, API
   socket, and vsock socket.

5. **KVM entrypoint wrapper**: Copies `docker-entrypoint-firecracker.sh` which
   runs `sudo chmod 666 /dev/kvm` before executing the original entrypoint.

   > **WHY**: The KVM device group ID varies across hosts (993 on Docker
   > Desktop, 108 on Ubuntu). The `judge0` user (UID 1000) isn't in the KVM
   > group inside the container. Without this fix, Firecracker fails with
   > `"KVM error: Permission denied (os error 13)"`.

6. **App code overlay**: Copies 4 files that don't exist in the base image:
   - `app/services/sandbox_runner/base.rb` — Abstract sandbox runner interface
   - `app/services/sandbox_runner/firecracker.rb` — Firecracker VM lifecycle
   - `app/jobs/sandbox_job.rb` — Job dispatcher (replaces IsolateJob)
   - `app/helpers/isolate_runner.rb` — Routes to SandboxJob when
     `SANDBOX_BACKEND=firecracker`

7. **ENV**: Sets `SANDBOX_BACKEND=firecracker` and kernel/rootfs paths.

8. **Entrypoint**: Uses the KVM-fixing wrapper entrypoint.

9. **CMD**: `/api/scripts/workers` — starts Resque workers that pick up
   submissions from Redis and execute them in MicroVMs.

---

## docker-compose.yml

### Services

#### `server` (API)
- **Image**: `akanoob/vjudge:latest` (pulled from Docker Hub, NOT built locally)
- **Port**: 2358
- **Volume mounts** (overlays on pre-built image):
  - `vjudge.conf` → mounted to both `/vjudge.conf` AND `/judge0.conf`
    (backward compatibility — base image's `load-config` checks `/judge0.conf`)
  - `scripts/load-config` → updated script that checks `vjudge.conf` first
  - `app/helpers/isolate_runner.rb` → routing to SandboxJob
  - `app/jobs/sandbox_job.rb` → Firecracker job handler
  - `app/services/sandbox_runner/` → runner abstraction

> **WHY volume mounts instead of build?** The base image (`judge0/compilers:1.4.0`)
> uses Debian Buster whose apt repos are EOL (404 errors). Building the server
> Dockerfile from scratch fails at `apt-get update`. The pre-pushed
> `akanoob/vjudge:latest` was built before EOL, so we overlay our changes via
> mounts.

#### `worker` (Execution Engine)
- **Image**: `akanoob/vjudge:firecracker` (built locally from `Dockerfile.firecracker`)
- **Privileged mode**: Required for `/dev/kvm` access
- **Device**: `/dev/kvm` passed through from host
- **tmpfs**: `/tmp/firecracker-vms` — 4GB tmpfs with exec permissions for VM
  working directories (rootfs copies, sockets, logs)
- **Volume mounts**:
  - `vjudge.conf` → dual-mounted like server
  - `firecracker/images/` → rootfs ext4 images (read-only source)
  - `scripts/load-config` → updated config loader

#### `db` (PostgreSQL 16.2)
- Reads credentials from `vjudge.conf` via `env_file`
- Database name: `vjudge`, user: `vjudge`
- Data persisted in `judge0_data` Docker volume

#### `redis` (Redis 7.2.4)
- Password from `vjudge.conf` via `env_file`
- No persistence (appendonly disabled)

---

## Extra Steps Added for Firecracker

These are the fixes and additions beyond the original Judge0 architecture that
were required to make Firecracker MicroVM execution work:

### 1. KVM Permission Fix (`docker-entrypoint-firecracker.sh`)

**Problem**: `/dev/kvm` inside the container is owned by `root:993` with
permissions `rw-rw----`. The `judge0` user (UID 1000) can't access it.

**Fix**: The entrypoint wrapper runs `sudo chmod 666 /dev/kvm` before starting
the original entrypoint. This opens KVM to all users inside the container.

```bash
#!/bin/bash
if [ -e /dev/kvm ]; then
  sudo chmod 666 /dev/kvm
fi
exec /api/docker-entrypoint.sh "$@"
```

### 2. CI Kernel Instead of Quickstart Kernel

**Problem**: Firecracker's quickstart kernels use virtio legacy. Since
Firecracker v1.7+, the VMM uses virtio 1.0 (modern) MMIO devices. Using a
quickstart kernel causes `"probe of virtio0 failed with error -22"` and the
rootfs drive is never found.

**Fix**: Download the CI kernel from Firecracker's S3 bucket:
```
https://s3.amazonaws.com/spec.ccfc.min/firecracker-ci/v1.12/x86_64/vmlinux-5.10.233-no-acpi
```

### 3. App Code Overlay (SandboxRunner Abstraction)

**Problem**: The base image only has `IsolateJob` which calls the `isolate`
binary directly. There's no abstraction for alternative sandboxes.

**Fix**: Added 4 new files:
- `SandboxRunner::Base` — defines the sandbox interface
- `SandboxRunner::Firecracker` — Firecracker implementation
- `SandboxJob` — calls the appropriate runner based on `SANDBOX_BACKEND`
- Updated `IsolateRunner.job_class` to route to `SandboxJob`

These are `COPY`'d into the worker image and volume-mounted into the server.

### 4. Config File Rename and Dual-Mount

**Problem**: Renamed config from `judge0.conf` to `vjudge.conf`, but the base
image's `load-config` script only checks for `judge0.conf`.

**Fix**:
- Updated `scripts/load-config` to check `vjudge.conf` first, fall back to
  `judge0.conf`
- Mount `vjudge.conf` to BOTH `/vjudge.conf` and `/judge0.conf` in compose
- Volume-mount the updated `load-config` into both server and worker

### 5. Privileged Mode + tmpfs

**Problem**: Firecracker needs KVM and tmpfs for VM working directories.

**Fix** in `docker-compose.yml`:
```yaml
privileged: true
devices:
  - /dev/kvm:/dev/kvm
tmpfs:
  - /tmp/firecracker-vms:exec,size=4G,mode=1777
```

### 6. Line Ending Fix (Windows/WSL2)

**Problem**: When editing scripts on Windows, files get CRLF line endings.
Bash inside the container fails with `syntax error near unexpected token`.

**Fix**: All shell scripts mounted into containers must have Unix (LF) line
endings. Use `.gitattributes` or convert with:
```powershell
$c = Get-Content "script.sh" -Raw
$c = $c -replace "`r`n", "`n"
[IO.File]::WriteAllText("script.sh", $c, [Text.UTF8Encoding]::new($false))
```

---

## Execution Flow (Submission Lifecycle)

```
Client POST /submissions
  │
  ▼
Server (Puma) ──► IsolateRunner.perform_later
  │                    │
  │        checks SANDBOX_BACKEND env var
  │                    │
  │         ┌──────────┴──────────┐
  │         ▼                     ▼
  │    IsolateJob            SandboxJob
  │    (legacy)         (Firecracker path)
  │                          │
  │              SandboxRunner::Firecracker.new
  │                          │
  └── Redis Queue ──► Worker picks up job
                             │
                    ┌────────┴────────┐
                    ▼                 ▼
              initialize_sandbox   stage_files
              (copy rootfs,        (boot VM,
               create workdir)      wait for agent,
                    │               send files)
                    ▼                 │
                 compile ◄────────────┘
                    │
                    ▼
                   run
                    │
                    ▼
              read results
              (stdout, stderr,
               time, memory)
                    │
                    ▼
                 cleanup
              (kill VM, rm workdir)
```

---

## Required Host Files

```
project/
├── vjudge.conf                          # Configuration (env vars)
├── docker-compose.yml                   # Service definitions
├── Dockerfile.firecracker               # Worker image build
├── docker-entrypoint.sh                 # Server entrypoint (start cron)
├── docker-entrypoint-firecracker.sh     # Worker entrypoint (fix KVM)
├── scripts/load-config                  # Config loader (must have LF endings)
├── app/
│   ├── helpers/isolate_runner.rb        # Job routing
│   ├── jobs/sandbox_job.rb              # Firecracker job handler
│   └── services/sandbox_runner/
│       ├── base.rb                      # Abstract sandbox interface
│       └── firecracker.rb               # Firecracker VM lifecycle
└── firecracker/
    └── images/
        └── rootfs-python.ext4           # Guest rootfs with Python + agent
```

---

## Troubleshooting

| Symptom | Cause | Fix |
|---------|-------|-----|
| `KVM error: Permission denied` | `/dev/kvm` not accessible | Ensure `docker-entrypoint-firecracker.sh` runs `chmod 666 /dev/kvm` |
| `probe of virtio0 failed -22` | Wrong kernel (quickstart vs CI) | Use CI kernel from `spec.ccfc.min` S3 bucket |
| `Guest agent did not start in time` | Agent not responding on vsock | Check rootfs has `/init` → `/usr/local/bin/vjudge-agent`, verify kernel has vsock support |
| `syntax error near unexpected token` | CRLF line endings in scripts | Convert to LF: remove `\r\n`, replace with `\n` |
| `db:create` fails | Config not loaded | Verify `vjudge.conf` mounted at `/judge0.conf` AND `load-config` mounted |
| `Puma: can't convert nil into Integer` | `RAILS_MAX_THREADS` is nil | Config not sourced — check `load-config` and config mount paths |
| `Empty PUT request` (Firecracker API) | JSON body lost in shell escaping | Pipe JSON via `cat <<EOF | curl -d @-` instead of `-d '{...}'` |
