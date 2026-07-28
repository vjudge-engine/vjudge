# CLAUDE.md — VJudge

## Project Overview

VJudge is a Ruby on Rails 6.1 API-only application for **secure online code execution**. It is a drop-in replacement for [Judge0](https://github.com/judge0/judge0) that adds Firecracker MicroVM sandboxing as the primary execution backend (Isolate remains as a fallback). The API is fully Judge0-compatible — clients built for Judge0 work without code changes.

User code runs inside ephemeral Linux MicroVMs isolated at the hypervisor level (KVM). Snapshots of pre-booted VMs are cached on disk and in tmpfs; each submission restores from a snapshot (~150ms) rather than cold-booting (~8s), giving a 50× speedup.

**Key constraint:** This is a pure API service (no views, no assets). All text fields in requests and responses are Base64-encoded. Auth is token-based via HTTP headers.

---

## Architecture Overview

```
POST /submissions
  └── Rails API (Puma :2358)
        ├── PostgreSQL  ← stores Submission record (status: In Queue)
        └── Redis queue ← SandboxJob enqueued via Resque

Resque worker process
  └── SandboxJob#perform
        └── SandboxRunner::Firecracker  (or ::Isolate if SANDBOX_BACKEND=isolate)
              ├── SnapshotCache.restore(group)   ← ~150ms from tmpfs or disk
              ├── Spawn Firecracker MicroVM
      ├── vsock ↔ vjudge-agent (Go, PID 1 inside VM)
              │     reset → stage_files → compile → run → collect_results
              ├── Write results to PostgreSQL (status, time, memory, stdout, stderr…)
              └── HTTP PUT to callback_url (if set)
```

**Language groups:** Languages are mapped to dedicated rootfs groups (`gcc`, `beam`, `scripting`, `python`, `node`, `jvm`) plus the smaller fallback `all` group for anything not explicitly mapped.

**Snapshot storage layers:**
- Permanent disk: `/opt/firecracker/snapshots/{group}/` — `state.snap`, `memory.snap`, `rootfs.master.ext4`
- Hot tmpfs cache: `/tmp/firecracker-snapshots/{group}/` — TTL-evicted tmpfs cache sized by `docker-compose.yml`; the large legacy `all` group was split so it no longer dominates the hot set
- Per-VM rootfs: `/opt/firecracker/vm-rootfs/vm-{id}/rootfs.ext4` — on disk (not tmpfs) to avoid blowing the tmpfs budget

---

## Directory Map

```
app/
  controllers/          API endpoints: submissions, languages, statuses, sessions, health, info
  models/               Submission, Language (ActiveRecord)
  jobs/
    sandbox_job.rb      Resque job — orchestrates compile→run pipeline, picks backend
  services/
    base64_service.rb   Encode/decode helper (used by Submission model accessors)
    sandbox_runner/
      base.rb           Abstract interface every backend must implement
      firecracker.rb    Primary backend: MicroVM lifecycle, vsock protocol (~25 KB)
      snapshot_cache.rb Disk↔tmpfs TTL cache for group snapshots (210 lines)
  serializers/          ActiveModelSerializers for Submission, Language, Status
  helpers/
    config.rb           Config module — all ENV vars loaded as Ruby constants here
    isolate_runner.rb   Legacy enqueue facade (delegates to SandboxJob — do not bypass)
    system_info.rb      /system_info endpoint data
    nil_value.rb        Boolean nil-guard utility
  enumerations/
    status.rb           Status enum (IDs 1–14)

config/
  routes.rb             All API routes
  application.rb        API-only mode, Resque adapter, CORS middleware
  initializers/
    resque.rb           Redis connection + namespace

db/
  schema.rb             Authoritative schema — clients, languages, submissions tables
  seeds.rb              Loads language definitions from db/languages/
  languages/            active.rb + archived.rb — language seed rows (IDs 43–89+)
  migrate/              20+ migration files

firecracker/
  guest-agent/
    *.go                Go vsock listener sources — compiled into vjudge-agent
  rootfs/
    Dockerfile.*        One Dockerfile per language group
    build-rootfs.sh     Exports a Docker container → ext4 image for Firecracker
    build-all-rootfs.sh Builds all groups sequentially
    init.sh             /init script that starts /usr/local/bin/vjudge-agent inside the VM

scripts/
  load-config           Sources vjudge.conf into the environment
  server                Runs migrations, then starts Puma on :2358
  workers               Starts Resque workers + resque-scheduler

spec/
  controllers/          Controller unit tests
  models/               Model unit tests
  requests/             Integration tests (full HTTP stack)
  routing/              Route tests
  factories/            FactoryBot factories for Submission and Language
  support/              DatabaseCleaner, Shoulda Matchers, FactoryBot configs

docs/
  FLOW.md               Full execution sequence diagram — start here for the big picture
  BACKLOG.md            Prioritized optimization roadmap
  LANGUAGES.md          All 46+ supported language IDs and their fields

vjudge.conf             Master config file — source of truth for all ENV vars (~60 vars)
.rubocop.yml            Lint-only RuboCop (DisabledByDefault: true — see Code Style)
Dockerfile              Multi-stage: builder → production
Dockerfile.firecracker  Worker image (adds Firecracker binary, KVM tools)
docker-compose.yml      Production: server + worker + db + redis
docker-compose.dev.yml  Development: single container + db + redis
```

---

## Development Setup

### Docker (recommended)

```bash
cp vjudge.conf.example vjudge.conf       # edit as needed
docker compose -f docker-compose.dev.yml up
docker compose -f docker-compose.dev.yml exec vjudge bash
# inside the container:
rails db:create db:migrate db:seed
rails s -b 0.0.0.0 -p 2358
```

### Manual (Isolate backend — no KVM needed)

```bash
cp vjudge.conf.example vjudge.conf       # set SANDBOX_BACKEND=isolate
bundle install
rails db:create db:migrate db:seed
rails server -p 2358                     # API on :2358
bundle exec resque:workers               # workers in a separate terminal
```

### Production (Firecracker)

```bash
docker compose up -d                     # server + worker + db + redis
# Firecracker snapshots are created automatically on first worker start
# if FIRECRACKER_SNAPSHOT_DISK_DIR is empty
```

**Firecracker prerequisites:** Linux host with `/dev/kvm`, VT-x/AMD-V CPU, Docker. Pre-built rootfs images must exist at `FIRECRACKER_ROOTFS_DIR` (not committed to the repo — see [Rootfs Images](#rootfs-images-not-in-repo) below).

---

## Common Commands

```bash
# Tests
bundle exec rspec                          # full suite
bundle exec rspec spec/controllers/        # controllers only
bundle exec rspec spec/models/             # models only
bundle exec rspec spec/requests/           # integration tests
bundle exec rspec path/to/spec.rb:42       # single test by line

# Lint
bundle exec rubocop                        # only Lint/Metrics/Performance cops are active

# Database
rails db:create db:migrate db:seed         # fresh setup
rails db:migrate                           # apply pending migrations
rails db:schema:load                       # load schema.rb (faster than replaying all migrations)

# Console
rails console

# Model annotations (run after schema changes)
bundle exec annotate --models

# Build rootfs images (requires Docker + Linux, ~30 min)
cd firecracker/rootfs
./build-all-rootfs.sh                      # builds all language groups

# Recreate Firecracker snapshots manually (normally auto-created at worker start)
rails runner "SandboxRunner::Firecracker.create_snapshot('gcc')"
```

---

## Key Architectural Patterns

### Submission Lifecycle

```
POST /submissions
  → SubmissionsController#create
  → Submission.new + save  (status: In Queue, token: UUID)
  → IsolateRunner.perform_later(submission)   ← always use this facade
  → return { token: "..." }

Redis → Resque worker → SandboxJob#perform(submission_id)
  → SandboxRunner::Firecracker.new(submission)
  → restore snapshot from SnapshotCache           (~150ms)
  → stage_files via vsock                          (reset → stage)
  → compile (skip for interpreted languages)
  → run via vsock                                  (compile → run)
  → determine_status (map isolate metadata keys)
  → save results to Submission record
  → HTTP PUT to callback_url if set
```

For synchronous mode: `POST /submissions?wait=true` polls the DB inside the request until `status_id >= 3` (terminal) or the deadline. `ENABLE_WAIT_RESULT=false` disables this mode.

### Firecracker Snapshot Architecture

Snapshots are pre-built once at worker startup per language group and then reused for every submission.

**Critical invariant:** Firecracker bakes absolute file paths into `state.snap` at snapshot creation time. The snapshot must always be restored from the same absolute paths. Moving or renaming snapshot files will break restore — delete and recreate with `SandboxRunner::Firecracker.create_snapshot(group)`.

**Concurrency:** Each group has `MAX_VMS_PER_GROUP` flock slots (default 10). The flock-protected critical section during restore is only ~150ms; after restore, Firecracker holds its own FDs and multiple VMs per group run concurrently.

Key files: `app/services/sandbox_runner/firecracker.rb`, `app/services/sandbox_runner/snapshot_cache.rb`

### Language Group Mapping

Language IDs map to rootfs groups (see `LANGUAGE_ROOTFS_MAP` in `firecracker.rb`):

| Group   | Languages |
|---------|-----------|
| `gcc`   | C, C++, Assembly |
| `python`| Python 2/3 |
| `node`  | JavaScript, TypeScript |
| `jvm`   | Java |
| `all`   | Everything else (Ruby, Go, Rust, Haskell, etc.) |

Unrecognized IDs fall back to `all`. The `all` rootfs (~4 GB) contains every language runtime.

### vsock Protocol (Host ↔ Guest Agent)

The Ruby runner communicates with `vjudge-agent` inside the VM over `AF_VSOCK` (CID=3, port 5000) using length-prefixed JSON:

```
Host sends:    "<bytecount>\n<json>"
Guest replies: "<bytecount>\n<json>"
```

Action sequence per submission: `ping` → `reset` → `stage` → `compile` (if needed) → `run` → `shutdown`

Key files: `firecracker/guest-agent/*.go`

### Base64 Encoding

All text submission fields (`source_code`, `stdin`, `stdout`, `stderr`, `compile_output`, `expected_output`) are **stored Base64-encoded in PostgreSQL** and decoded transparently via `Submission` model accessors. `Base64Service` wraps `Base64.encode64` / `Base64.decode64`.

The API returns Base64-encoded values by default. Clients must Base64-encode inputs when posting with `base64_encoded=true`.

**Double-encode trap:** `Submission#source_code=` calls `Base64Service.encode` on assignment. The controller decodes incoming Base64 data in `submission_params` before assigning it to the model. Always pass raw (decoded) text to model setters.

### Config Module

`app/helpers/config.rb` loads all ENV vars into Ruby constants at boot time. **Config values do not update at runtime** — changing `vjudge.conf` requires a restart.

```ruby
Config::CPU_TIME_LIMIT      # 5.0 (default seconds)
Config::MAX_CPU_TIME_LIMIT  # 15.0 (ceiling for per-submission overrides)
Config::MEMORY_LIMIT        # 128000 (KB)
```

Always use `Config::CONSTANT_NAME` — never read `ENV` directly in application code.

### Status Codes

Defined in `app/enumerations/status.rb`. `status_id >= 3` means the submission is terminal (done).

| ID | Meaning |
|----|---------|
| 1  | In Queue |
| 2  | Processing |
| 3  | Accepted |
| 4  | Wrong Answer |
| 5  | Time Limit Exceeded |
| 6  | Compilation Error |
| 7–12 | Runtime Errors (SIGSEGV, SIGXFSZ, SIGFPE, SIGABRT, NZEC, Other) |
| 13 | Internal Error |
| 14 | Exec Format Error |

Status determination logic is in `SandboxJob#determine_status` (maps isolate-style metadata keys: `TO`→TLE, `SG`→signal-based RE, `RE`→NZEC, `XX`→Internal Error).

### Authentication & Authorization

Two independent optional token layers:
- **Authn:** every request must include `AUTHN_HEADER: AUTHN_TOKEN` (default header: `X-Auth-Token`). Disabled when `AUTHN_TOKEN` is blank.
- **Authz:** required for protected endpoints (`GET /submissions`, `DELETE /submissions/:token`). Header: `AUTHZ_HEADER: AUTHZ_TOKEN`.

All auth logic lives in `SessionsController`. `ApplicationController` inherits from it.

---

## API Endpoints

```
POST   /submissions              Create submission (add ?wait=true for synchronous result)
GET    /submissions              List submissions (paginated)
GET    /submissions/:token       Get submission by token
DELETE /submissions/:token       Delete submission
POST   /submissions/batch        Batch create (up to MAX_SUBMISSION_BATCH_SIZE)
GET    /submissions/batch        Batch show (?tokens=a,b,c)

GET    /languages                List active languages
GET    /languages/:id            Get language by ID
GET    /languages/all            All languages including archived

GET    /statuses                 List all statuses
POST   /authenticate             Verify authn token
POST   /authorize                Verify authz token
GET    /system_info              CPU/memory/OS info
GET    /config_info              Runtime configuration values
GET    /about, /version, /license, /statistics
GET    /workers                  Worker health check
```

---

## Rootfs Images (Not in Repo)

The `.ext4` rootfs images are **not committed to the repo** — they are large (768 MB–4 GB each). Build them locally or provide them separately:

```bash
cd firecracker/rootfs
./build-all-rootfs.sh               # requires Docker + root for loopback mount, ~30 min
# images written to firecracker/images/rootfs-{group}.ext4
```

The production `docker-compose.yml` mounts `./firecracker/images` → `/opt/firecracker/rootfs:ro`. If this directory is empty, Firecracker cold boot will fail with "No rootfs image found."

---

## Code Style

`.rubocop.yml` uses `DisabledByDefault: true` — **only Lint and select Metrics/Performance cops are active**. Style cops are almost entirely disabled.

Active cop categories worth knowing:
- All `Lint/*` — ambiguous operators, assignment in conditions, debugger statements, etc.
- `Metrics/BlockNesting` (max 4), `Metrics/ClassLength` (max 250), `Metrics/MethodLength` (max 30)
- `Performance/Count`, `Performance/Detect`, `Performance/FlatMap`

Naming conventions followed in the codebase (not RuboCop-enforced):
- `SCREAMING_SNAKE_CASE` for module constants (`Config::CPU_TIME_LIMIT`, `FC_BINARY`)
- `snake_case` for methods and variables
- `PascalCase` for classes and modules (`SandboxRunner::Firecracker`)
- `frozen_string_literal: true` at the top of service and helper files

---

## Testing Conventions

- **Framework:** RSpec Rails with FactoryBot factories
- **DatabaseCleaner:** resets the database between each test
- **Shoulda Matchers:** for model validation assertions
- **Controller specs** test individual actions in isolation; **request specs** test the full HTTP stack
- Factories live in `spec/factories/`; shared test helpers in `spec/support/`

```bash
bundle exec rspec                                      # full suite
bundle exec rspec spec/controllers/submissions_controller_spec.rb
bundle exec rspec spec/models/submission_spec.rb:42   # single example
```

---

## Configuration Reference

All variables are defined with defaults in `vjudge.conf` and loaded as `Config::*` constants via `app/helpers/config.rb`.

| Variable | Default | Purpose |
|----------|---------|---------|
| `SANDBOX_BACKEND` | `firecracker` | `firecracker` or `isolate` |
| `CPU_TIME_LIMIT` | `5.0` | Default CPU time limit (seconds) |
| `WALL_TIME_LIMIT` | `10.0` | Default wall time limit (seconds) |
| `MEMORY_LIMIT` | `128000` | Default memory limit (KB) |
| `MAX_VMS_PER_GROUP` | `10` | Concurrent VMs per language group |
| `SNAPSHOT_CACHE_TTL` | `300` | Seconds before idle snapshot evicted from tmpfs |
| `ENABLE_WAIT_RESULT` | `true` | Allow synchronous `?wait=true` mode |
| `ENABLE_CALLBACKS` | `true` | Allow `callback_url` webhooks |
| `ENABLE_BATCHED_SUBMISSIONS` | `true` | Allow batch endpoints |
| `MAX_SUBMISSION_BATCH_SIZE` | `20` | Max items per batch request |
| `AUTHN_HEADER` / `AUTHN_TOKEN` | — | API authentication |
| `AUTHZ_HEADER` / `AUTHZ_TOKEN` | — | Admin/protected endpoint authorization |
| `REDIS_HOST` / `REDIS_PORT` / `REDIS_PASSWORD` | — | Redis connection |
| `POSTGRES_HOST` / `POSTGRES_DB` / `POSTGRES_USER` / `POSTGRES_PASSWORD` | — | PostgreSQL connection |
| `COUNT` | `20` | Number of parallel Resque workers |

---

## Important Constraints & Gotchas

**KVM required for Firecracker.** The worker container requires `/dev/kvm` and runs `privileged: true`. Firecracker will not start without hardware virtualization. This means the worker cannot run on macOS, most CI hosts, or VMs without nested virt.

**`redis` gem is pinned to `< 4.6`.** Resque 2.x has compatibility issues with redis-rb 4.6+. Do not upgrade without verifying Resque compatibility.

**Snapshot paths are baked in.** Firecracker embeds absolute paths in `state.snap` at creation time. Never move or rename snapshot files after creation. If paths must change, delete the snapshot directory and recreate it.

**Rootfs images not in repo.** Must be built from `firecracker/rootfs/build-all-rootfs.sh` or obtained out-of-band.

**`IsolateRunner` is the enqueue facade.** Despite its name, `app/helpers/isolate_runner.rb` delegates to `SandboxJob` regardless of backend. Always use `IsolateRunner.perform_later(submission)` to enqueue — it also handles `queued_at` and `queue_host` tracking.

**Go guest agent.** `vjudge-agent` is a Go binary built from `firecracker/guest-agent/*.go`. It uses raw `golang.org/x/sys/unix` vsock syscalls, runs as PID 1 inside the VM via `/init`, and avoids the Python runtime dependency.

**`wait=true` is a polling loop.** The synchronous mode sleeps 0.5 s and polls PostgreSQL — not ActionCable or SSE. With high load, prefer async mode and use `callback_url`.

**Base64 double-encode trap.** `Submission#source_code=` encodes on assignment. The controller decodes incoming Base64 data in `submission_params` before assigning to the model. Assigning already-encoded data to the setter will double-encode it.

**Rails 6.1 (not 7.x).** Some newer Rails APIs are unavailable. Do not apply Rails 7 patterns (e.g., `config.active_support.cache_format_version`, Hotwire, etc.).

**tmpfs sizing.** `docker-compose.yml` mounts two tmpfs inside the worker:
- `/tmp/firecracker-vms` — 512 MB (per-VM sockets/logs)
- `/tmp/firecracker-snapshots` — 4 GB (hot snapshot cache, 5 groups × ~768 MB each)

---

## CI/CD

**GitHub Actions:** `.github/workflows/docker-image-ci.yml`
- Triggers on PR merge to `main`
- Builds and pushes two images to Docker Hub:
  - `akanoob/vjudge:latest` — production Rails API image
  - `akanoob/vjudge:firecracker` — Resque worker image with Firecracker tooling
- Tags with both `latest` and commit SHA

---

## Optimization Roadmap

See `docs/BACKLOG.md` for the full prioritized list.

| Step | Status | Description |
|------|--------|-------------|
| 1 | **Done** | Snapshot/Restore — 50× speedup (8 s → 150 ms) |
| 2 | Planned | VM Pool — pre-warmed VMs per worker to eliminate restore latency |
| 3 | Done | Rewrite `vjudge-agent` in Go — eliminate Python 2.7 overhead |
| 4 | Planned | cgroup v2 host-side quotas — prevent OOM under high concurrency |
| 5 | Planned | Firecracker `jailer` hardening — defense-in-depth for KVM breakout |

The two-tier snapshot cache (disk → tmpfs) was designed so that large groups that don't fit simultaneously in tmpfs can be evicted and reloaded on demand, rather than requiring all groups to be hot at all times.

---

## Critical Files to Read First

| File | Why |
|------|-----|
| `docs/FLOW.md` | Full execution sequence diagram — best starting point |
| `app/services/sandbox_runner/firecracker.rb` | Entire MicroVM lifecycle: snapshot restore, vsock, concurrency |
| `app/services/sandbox_runner/snapshot_cache.rb` | Disk↔tmpfs caching, TTL eviction, flock safety |
| `app/jobs/sandbox_job.rb` | Orchestrates compile→run pipeline, backend selection, callbacks |
| `app/helpers/config.rb` | All runtime configuration constants |
| `app/models/submission.rb` | Base64 accessors, validations, defaults |
| `firecracker/guest-agent/*.go` | The other half of the vsock conversation |
| `vjudge.conf` | Every configurable parameter with defaults and comments |
