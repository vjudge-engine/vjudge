# GCC Rootfs — Binutils Fix for Firecracker MicroVMs

## Problem

C and C++ submissions failed with compilation errors when running inside Firecracker MicroVMs:

```
gcc: fatal error: cannot execute 'as': execvp: No such file or directory
```

Followed by (after adding `binutils`):

```
collect2: fatal error: cannot find 'ld'
compilation terminated.
```

Meanwhile, Python, Java, and JavaScript submissions worked fine — the issue was **isolated to the GCC rootfs**.

## Root Cause

Three issues combined to break GCC compilation inside the MicroVM:

### 1. Missing `binutils` package

The original `Dockerfile.gcc` installed `libc6-dev` (headers + static libs) but **not `binutils`**, which provides:
- `as` — the GNU assembler
- `ld` — the GNU linker

GCC invokes `as` to assemble `.s` files and `collect2` (GCC's internal linker wrapper) invokes `ld` to link object files.

### 2. GCC `collect2` does not search `bin/` for `ld`

After adding `binutils`, symlinks were created in each GCC prefix's `bin/` directory:

```
/usr/local/gcc-9.2.0/bin/ld → /usr/bin/ld
```

But `collect2` does **not** search the `bin/` directory. It searches `COMPILER_PATH`, which resolves to:

```
/usr/local/gcc-9.2.0/libexec/gcc/x86_64-pc-linux-gnu/9.2.0/
/usr/local/gcc-9.2.0/libexec/gcc/
```

So even with `ld` in `bin/`, `collect2` never found it.

### 3. Symlink chains break across rootfs boundary

Ubuntu's `binutils` installs via a chain of symlinks:

```
/usr/bin/ld → x86_64-linux-gnu-ld → x86_64-linux-gnu-ld.bfd  (actual ELF binary)
/usr/bin/as → x86_64-linux-gnu-as  (actual ELF binary)
```

Creating symlinks from GCC's `bin/` to `/usr/bin/ld` added another layer. Inside the Firecracker MicroVM, relative symlink resolution can fail depending on how paths are traversed, causing "cannot find" errors even when the target exists.

## Fix Applied

### `Dockerfile.gcc` — Three changes

**1. Added `binutils` package:**

```dockerfile
RUN apt-get update && apt-get install -y --no-install-recommends \
    ...
    libc6-dev \
    binutils \       # <-- ADDED: provides as, ld
    && rm -rf /var/lib/apt/lists/*
```

**2. Copied actual binaries (not symlinks) into `bin/`:**

```dockerfile
cp /usr/bin/x86_64-linux-gnu-as  "$gcc_dir/bin/as"
cp /usr/bin/x86_64-linux-gnu-ld.bfd "$gcc_dir/bin/ld"
```

Using `cp` with the final ELF binary avoids the symlink chain entirely.

**3. Copied `ld` into `libexec/` where `collect2` actually searches:**

```dockerfile
for libexec_dir in "$gcc_dir"/libexec/gcc/*/*/; do
  [ -d "$libexec_dir" ] && cp /usr/bin/x86_64-linux-gnu-ld.bfd "$libexec_dir/ld";
done
```

This places `ld` at e.g. `/usr/local/gcc-9.2.0/libexec/gcc/x86_64-pc-linux-gnu/9.2.0/ld` — exactly where `collect2` looks via `COMPILER_PATH`.

### `build-rootfs.sh` — WSL ext4 corruption fix

Building the ext4 image directly on `/mnt/c/` (NTFS via WSL) caused filesystem corruption. `mkfs.ext4` + `mount -o loop` on NTFS produces a corrupt image that reports as `data` instead of `Linux ext4 filesystem`.

**Fix:** Build in `/tmp` (native Linux ext4), then `cp` to the output directory:

```bash
BUILD_EXT4=$(mktemp /tmp/rootfs-XXXXXX.ext4)
dd if=/dev/zero of="${BUILD_EXT4}" bs=1M count="${SIZE_MB}"
mkfs.ext4 "${BUILD_EXT4}"
# ... mount, populate, unmount ...
cp "${BUILD_EXT4}" "${ROOTFS_FILE}"   # flat copy to NTFS is safe
```

## How GCC Finds Tools — Reference

When you run `/usr/local/gcc-9.2.0/bin/gcc main.c`:

```
gcc (driver)
  ├── cc1 (compiler: .c → .s)          found in: libexec/gcc/<target>/<ver>/
  ├── as  (assembler: .s → .o)         found in: bin/ or PATH
  └── collect2 (linker wrapper)         found in: libexec/gcc/<target>/<ver>/
        └── ld (actual linker: .o → ELF) found in: COMPILER_PATH (libexec dirs)
```

`COMPILER_PATH` for GCC 9.2.0:
```
/usr/local/gcc-9.2.0/libexec/gcc/x86_64-pc-linux-gnu/9.2.0/
/usr/local/gcc-9.2.0/libexec/gcc/
```

`collect2` searches for `ld` in `COMPILER_PATH` directories **only** — not in `bin/` and not in `PATH`.

## Rebuild Steps

```bash
# From WSL (not PowerShell)
cd /mnt/c/Users/<user>/Desktop/judge0/firecracker/rootfs
sudo bash ./build-rootfs.sh gcc 1024
```

Then restart the worker (or let the bind mount auto-detect):
```powershell
docker compose restart worker
```

## Verification

```powershell
$src = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes(
  "#include<stdio.h>`nint main(){printf(""hello from c\n"");return 0;}"))
$body = '{"source_code":"' + $src + '","language_id":50,"base64_encoded":true}'
$resp = Invoke-RestMethod -Uri "http://localhost:2358/submissions" `
  -Method POST -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) `
  -ContentType "application/json; charset=utf-8"
Start-Sleep 45
Invoke-RestMethod -Uri "http://localhost:2358/submissions/$($resp.token)?base64_encoded=false"
```

Expected: `status: Accepted`, `stdout: hello from c`
