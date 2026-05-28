# Languages Registry

## active.rb

Defines **46 languages** (IDs 43–89) loaded into the `languages` table by `db/seeds.rb`.

### Entry Fields

| Field | Required | Description |
|-------|----------|-------------|
| `id` | Yes | Unique integer, used as `language_id` in API submissions |
| `name` | Yes | Display name with version |
| `is_archived` | Yes | `false` = active, `true` = hidden from API |
| `source_file` | Yes | Filename source code is written to before compile/run |
| `compile_cmd` | No | Compile command. `%s` is replaced with compiler flags. Omit for interpreted languages |
| `run_cmd` | No | Command to execute the compiled binary or script |

### Language Index

| ID | Language | Type | Runtime Path |
|----|----------|------|-------------|
| 43 | Plain Text | run | `/bin/cat` |
| 44 | Executable | run | `./a.out` |
| 45 | Assembly (NASM 2.14.02) | compile+run | `/usr/local/nasm-2.14.02` |
| 46 | Bash (5.0.0) | run | `/usr/local/bash-5.0` |
| 47 | Basic (FBC 1.07.1) | compile+run | `/usr/local/fbc-1.07.1` |
| 48 | C (GCC 7.4.0) | compile+run | `/usr/local/gcc-7.4.0` |
| 49 | C (GCC 8.3.0) | compile+run | `/usr/local/gcc-8.3.0` |
| 50 | C (GCC 9.2.0) | compile+run | `/usr/local/gcc-9.2.0` |
| 51 | C# (Mono 6.6.0.161) | compile+run | `/usr/local/mono-6.6.0.161` |
| 52 | C++ (GCC 7.4.0) | compile+run | `/usr/local/gcc-7.4.0` |
| 53 | C++ (GCC 8.3.0) | compile+run | `/usr/local/gcc-8.3.0` |
| 54 | C++ (GCC 9.2.0) | compile+run | `/usr/local/gcc-9.2.0` |
| 55 | Common Lisp (SBCL 2.0.0) | run | `/usr/local/sbcl-2.0.0` |
| 56 | D (DMD 2.089.1) | compile+run | `/usr/local/d-2.089.1` |
| 57 | Elixir (1.9.4) | run | `/usr/local/elixir-1.9.4` |
| 58 | Erlang (OTP 22.2) | run | `/usr/local/erlang-22.2` |
| 59 | Fortran (GFortran 9.2.0) | compile+run | `/usr/local/gcc-9.2.0` |
| 60 | Go (1.13.5) | compile+run | `/usr/local/go-1.13.5` |
| 61 | Haskell (GHC 8.8.1) | compile+run | `/usr/local/ghc-8.8.1` |
| 62 | Java (OpenJDK 13.0.1) | compile+run | `/usr/local/openjdk13` |
| 63 | JavaScript (Node.js 12.14.0) | run | `/usr/local/node-12.14.0` |
| 64 | Lua (5.3.5) | compile+run | `/usr/local/lua-5.3.5` |
| 65 | OCaml (4.09.0) | compile+run | `/usr/local/ocaml-4.09.0` |
| 66 | Octave (5.1.0) | run | `/usr/local/octave-5.1.0` |
| 67 | Pascal (FPC 3.0.4) | compile+run | `/usr/local/fpc-3.0.4` |
| 68 | PHP (7.4.1) | run | `/usr/local/php-7.4.1` |
| 69 | Prolog (GNU Prolog 1.4.5) | compile+run | `/usr/local/gprolog-1.4.5` |
| 70 | Python (2.7.17) | run | `/usr/local/python-2.7.17` |
| 71 | Python (3.8.1) | run | `/usr/local/python-3.8.1` |
| 72 | Ruby (2.7.0) | run | `/usr/local/ruby-2.7.0` |
| 73 | Rust (1.40.0) | compile+run | `/usr/local/rust-1.40.0` |
| 74 | TypeScript (3.7.4) | compile+run | `/usr/bin/tsc` + `/usr/local/node-12.14.0` |
| 75 | C (Clang 7.0.1) | compile+run | `/usr/bin/clang-7` |
| 76 | C++ (Clang 7.0.1) | compile+run | `/usr/bin/clang++-7` |
| 77 | COBOL (GnuCOBOL 2.2) | compile+run | `/usr/local/gnucobol-2.2` |
| 78 | Kotlin (1.3.70) | compile+run | `/usr/local/kotlin-1.3.70` |
| 79 | Objective-C (Clang 7.0.1) | compile+run | `/usr/bin/clang-7` |
| 80 | R (4.0.0) | run | `/usr/local/r-4.0.0` |
| 81 | Scala (2.13.2) | compile+run | `/usr/local/scala-2.13.2` |
| 82 | SQL (SQLite 3.27.2) | run | `/usr/bin/sqlite3` |
| 83 | Swift (5.2.3) | compile+run | `/usr/local/swift-5.2.3` |
| 84 | Visual Basic.Net (vbnc) | compile+run | `/usr/bin/vbnc` |
| 85 | Perl (5.28.1) | run | `/usr/bin/perl` |
| 86 | Clojure (1.10.1) | run | `/usr/local/clojure-1.10.1` |
| 87 | F# (.NET Core SDK 3.1.202) | run | `/usr/local/dotnet-sdk` |
| 88 | Groovy (3.0.3) | compile+run | `/usr/local/groovy-3.0.3` |
| 89 | Multi-file program | special | — |

### Notes

- All runtimes come from the `judge0/compilers:1.4.0` Docker image.
- System-path languages (Clang, Perl, VB.Net, SQLite) use `/usr/bin/` instead of `/usr/local/`.
- `%s` in `compile_cmd` is replaced with user-provided compiler flags at runtime.
- ID 89 (Multi-file) has no `compile_cmd` or `run_cmd` — handled separately by the submission pipeline.

---

## Adding a New Language

### A) Language already in `judge0/compilers:1.4.0`

> Example: Adding Ruby (ID 72) with its own rootfs

**Step 1** — Create `firecracker/rootfs/Dockerfile.ruby`:

```dockerfile
FROM judge0/compilers:1.4.0 AS compilers
FROM ubuntu:22.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
    bash coreutils ca-certificates && rm -rf /var/lib/apt/lists/*
COPY --from=compilers /usr/local/python-2.7.17 /usr/local/python-2.7.17
COPY --from=compilers /usr/local/ruby-2.7.0 /usr/local/ruby-2.7.0
RUN mkdir -p /sandbox/box /sandbox/tmp /sandbox/meta
```

**Step 2** — Add to `LANGUAGE_ROOTFS_MAP` in `app/services/sandbox_runner/firecracker.rb`:

```ruby
"ruby" => %w[72],
```

**Step 3** — Build rootfs (Linux only):

```bash
cd firecracker/rootfs
sudo ./build-rootfs.sh ruby 512
```

**Step 4** — Rebuild & test:

```bash
docker compose build server worker
docker compose up -d
docker compose exec server rails db:seed
```

### B) Language NOT in `judge0/compilers:1.4.0`

> Example: Adding Zig (new ID 90)

**Step 1** — Add entry to `db/languages/active.rb`:

```ruby
{
  id: 90,
  name: "Zig (0.11.0)",
  is_archived: false,
  source_file: "main.zig",
  compile_cmd: "/usr/local/zig-0.11.0/zig build-exe %s main.zig",
  run_cmd: "./main"
}
```

**Step 2** — Create `firecracker/rootfs/Dockerfile.zig` (install from source):

```dockerfile
FROM judge0/compilers:1.4.0 AS compilers
FROM ubuntu:22.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
    bash coreutils ca-certificates curl xz-utils && rm -rf /var/lib/apt/lists/*
COPY --from=compilers /usr/local/python-2.7.17 /usr/local/python-2.7.17
RUN curl -fsSL https://ziglang.org/download/0.11.0/zig-linux-x86_64-0.11.0.tar.xz \
    | tar -xJ -C /usr/local && mv /usr/local/zig-linux-x86_64-0.11.0 /usr/local/zig-0.11.0
RUN mkdir -p /sandbox/box /sandbox/tmp /sandbox/meta
```

**Step 3** — Map, build, seed:

```bash
# Add to LANGUAGE_ROOTFS_MAP in firecracker.rb:
#   "zig" => %w[90],

cd firecracker/rootfs
sudo ./build-rootfs.sh zig 768

docker compose build server worker
docker compose up -d
docker compose exec server rails db:seed
```

---

## Key Rules

1. **Every rootfs MUST include the guest agent binary** — `/usr/local/bin/vjudge-agent` is installed by `build-rootfs.sh` and started by `/init`.
2. **`rootfs-all.ext4` is the safety net** — unmapped languages fall back to it, but it should stay small. Split large runtime families into dedicated groups instead of growing `all` indefinitely.
3. **Runtime paths must match `active.rb`** — verify against the rebuilt rootfs image or Dockerfile compatibility shims, not an old Judge0 compilers image:
   ```bash
    docker run --rm vjudge-rootfs-<group> /bin/sh -lc '<expected command> --version'
   ```
4. **Rootfs builds require Linux** — uses `mount -o loop` and `sudo`.
5. **Seed DB after adding languages** — `docker compose exec server rails db:seed`.

## Quick Checklist

- [ ] Language in `judge0/compilers:1.4.0`? Check runtime path
- [ ] Verify the legacy runtime path still works inside `vjudge-rootfs-<group>`
- [ ] Add entry to `db/languages/active.rb`
- [ ] Create/update `firecracker/rootfs/Dockerfile.<group>`
- [ ] Ensure the Dockerfile only provides language runtimes; `build-rootfs.sh` injects the Go guest agent
- [ ] Add language ID to `LANGUAGE_ROOTFS_MAP` in `firecracker.rb`
- [ ] Build rootfs: `sudo ./build-rootfs.sh <group> <size_mb>`
- [ ] Rebuild Docker: `docker compose build server worker`
- [ ] Seed DB: `docker compose exec server rails db:seed`
- [ ] Test submission with new `language_id`
