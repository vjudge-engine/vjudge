
# Firecracker Guest Agent: Go → Python Migration

## Summary

The Firecracker guest agent (`vjudge-agent`) was rewritten from Go to Python 2.7 to fix a vsock socket compatibility issue in the Go runtime. The Go `net.FileListener()` API does not support `AF_VSOCK` (address family 40) sockets, causing the agent to crash on startup with `"protocol not supported"` — even though the kernel vsock transport is fully functional.

## Root Cause

The Go agent in `firecracker/guest-agent/main.go` used raw syscalls to create an `AF_VSOCK` socket (which worked), then wrapped it with `os.NewFile()` + `net.FileListener()` to get a standard `net.Listener` interface:

```go
fd, _ := syscall.Socket(40, syscall.SOCK_STREAM, 0)   // ✅ Works
// ... bind, listen via raw syscalls ...
file := os.NewFile(uintptr(fd), "vsock-listener")
listener, err := net.FileListener(file)                 // ❌ Fails
```

`net.FileListener()` internally calls `getsockname()` and tries to map the socket address family to a Go `net.Addr` type. Since Go's standard library has no mapping for `AF_VSOCK` (family 40), it returns `"protocol not supported"`. This is a Go runtime limitation, not a Firecracker or kernel issue.

> **Note:** Go added experimental vsock support in Go 1.21+ via `golang.org/x/sys/unix`, but the agent was compiled with an older Go version that lacks this.

## What Changed

### Replaced Files

| Before (Go) | After (Python) |
|---|---|
| `firecracker/guest-agent/main.go` | `firecracker/guest-agent/vjudge-agent.py` |
| `firecracker/guest-agent/go.mod` | *(removed)* |
| `firecracker/guest-agent/build-agent.sh` | *(removed)* |
| `firecracker/guest-agent/vjudge-agent` (binary) | *(removed)* |

### How the Python Agent Handles vsock

Python 2.7 also lacks native `AF_VSOCK` support, but unlike Go, we can bypass the standard library entirely using `ctypes` to call libc socket functions directly:

```python
libc = ctypes.CDLL(ctypes.util.find_library("c"), use_errno=True)

fd = libc.socket(AF_VSOCK, SOCK_STREAM, 0)      # raw socket()
libc.bind(fd, sockaddr_vm_struct, 16)            # raw bind()
libc.listen(fd, 5)                               # raw listen()
client_fd = libc.accept(fd, ...)                 # raw accept()
```

All I/O is done through `os.read()` / `os.write()` on the raw file descriptors — no wrapper libraries that would reject the unknown address family.

### Protocol & Behavior

The protocol is **identical** — no changes to the host-side Ruby code (`SandboxRunner::Firecracker`) were needed for the agent swap:

- **Transport:** vsock, CID=any, port 5000
- **Framing:** `<length>\n<json_body>` (length-prefixed JSON)
- **Actions:** `ping`, `stage`, `compile`, `run`, `shutdown`
- **Response format:** Same JSON structure with `status`, `stdout`, `stderr`, `metadata`

### Updated Build Files

| File | Change |
|---|---|
| `firecracker/rootfs/init.sh` | `exec` now runs `python2.7 /usr/local/bin/vjudge-agent.py` instead of the Go binary |
| `firecracker/rootfs/build-rootfs.sh` | Installs `vjudge-agent.py` (script) instead of `vjudge-agent` (binary) |
| `firecracker/rootfs/Dockerfile.base` | Added `python-2.7.17` from `judge0/compilers` (agent dependency) |
| `firecracker/rootfs/Dockerfile.gcc` | Added `python-2.7.17` from `judge0/compilers` |
| `firecracker/rootfs/Dockerfile.jvm` | Added `python-2.7.17` from `judge0/compilers` |
| `firecracker/rootfs/Dockerfile.python` | Already had Python 2.7 — no change needed |

### Other Fixes Applied

1. **Kernel URL** (`Dockerfile.firecracker`): Changed from `v1.9/vmlinux-6.1.102` to `v1.12/vmlinux-5.10.233-no-acpi`. The v1.9 kernel was missing `CONFIG_VIRTIO_MMIO_CMDLINE_DEVICES`, which prevented Firecracker from exposing virtio devices to the guest via kernel boot parameters.

2. **CONNECT protocol** (`firecracker.rb`): The `send_to_agent` method now reads Firecracker's `"OK <port>\n"` response after sending `CONNECT <port>\n` on the vsock Unix socket. Without this, the subsequent JSON write would hit a broken pipe.

3. **Subprocess timeout** (`vjudge-agent.py`): Python 2.7's `subprocess.communicate()` does not accept a `timeout` parameter. The agent uses `threading.Thread` + `thread.join(timeout)` for wall-time enforcement instead.

4. **Time Limit Exceeded (TLE) Detection** (`vjudge-agent.py`): 
   - Fixed `RLIMIT_CPU` where soft limit == hard limit caused the kernel to emit `SIGKILL` instead of `SIGXCPU`. We now set `soft = limit + 1` and `hard = limit + 2`.
   - Restored `signal.signal(signal.SIGXCPU, signal.SIG_DFL)` in the `preexec_fn` block because Python automatically hooks `SIGXCPU` and ignores it, which broke TLE detection for Python scripts.
   - Refactored metadata mapping so `exitcode` and `exitsig` match exactly what the Ruby runner expects (was originally `exit-code` and `exit-signal`).
   
5. **API Resiliency & Container Synchronization**:
   - Fixed `app/controllers/sessions_controller.rb` to `rescue_from ActionDispatch::Http::Parameters::ParseError` and return `400 Bad Request` instead of crashing the server on malformed JSON.
   - Set a static `SECRET_KEY_BASE` in `judge0.conf` so both Server and Worker containers can securely authenticate jobs through Redis without mismatched cryptographic signatures on boot.

## Why Python 2.7?

Python 2.7.17 is already present in the `judge0/compilers:1.4.0` image that all rootfs Dockerfiles use as a build stage. It adds ~30MB to rootfs images that don't already include it (base, gcc, jvm). The Python rootfs already had it.

Python 3.8.1 is also available in the Python rootfs but not in base/gcc/jvm. Using 2.7 avoids adding a second large Python installation to every rootfs variant.

## Trade-offs

| | Go Agent | Python Agent |
|---|---|---|
| **Startup time** | ~10ms | ~500ms (Python interpreter init) |
| **Binary size** | ~5MB (static) | ~0 (script), but needs Python 2.7 runtime (~30MB) |
| **vsock support** | ❌ Broken (`net.FileListener` rejects AF_VSOCK) | ✅ Works (ctypes bypasses stdlib) |
| **Dependencies** | None (static binary) | Python 2.7 in rootfs |
| **Boot timeout** | 5s was sufficient | 15s to accommodate Python startup |

## Testing

Verified end-to-end with a Python submission (`language_id=71`):

```
[1/4] Creating sandbox...
[2/4] Staging files...
[3/4] Running code inside VM...
[4/4] Output:
--- STDOUT ---
Hello from Firecracker Sandbox manually!
--- STDERR ---
(empty)
```

## Future Considerations

- **Upgrade to Python 3:** If/when the base rootfs includes Python 3, the agent can be ported. The main Python-2-specific constructs are `print` statements and `bytes.decode("utf-8", "replace")` vs `errors="replace"`.
- **Go with vsock library:** If the Go agent is rebuilt with Go 1.21+ and `golang.org/x/sys/unix.ListenVsock()`, the Go approach would work again. This would eliminate the Python runtime dependency and restore fast startup.
