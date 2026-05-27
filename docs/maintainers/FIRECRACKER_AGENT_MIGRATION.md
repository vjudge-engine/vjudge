
# Firecracker Guest Agent Migration Notes

## Summary

The Firecracker guest agent is now a Go binary again. It keeps the original
length-prefixed JSON protocol, but it avoids the old Go runtime failure mode by
staying on raw `golang.org/x/sys/unix` vsock syscalls instead of wrapping the
socket with `net.FileListener()`.

## Current State

- Source: `firecracker/guest-agent/*.go`
- Output: `/usr/local/bin/vjudge-agent`
- Startup path: `firecracker/rootfs/init.sh` → `exec /usr/local/bin/vjudge-agent`
- Transport: vsock, CID any, port 5000
- Framing: `<length>\n<json_body>`
- Actions: `ping`, `reset`, `stage`, `compile`, `run`, `shutdown`

## Historical Context

An earlier Go implementation created the `AF_VSOCK` socket successfully but then
handed it to `net.FileListener()`. That failed because the Go networking stack
could not map `AF_VSOCK` to a standard `net.Addr` type.

The temporary workaround was a Python 2.7 agent that used raw libc syscalls via
`ctypes`. That workaround is no longer the active design.

## What Changed In The Current Go Agent

- The agent keeps the listener and accepted client sockets on raw Unix syscalls.
- The host-side Ruby protocol in `SandboxRunner::Firecracker` stayed unchanged.
- `build-rootfs.sh` now compiles the Go agent and injects it into every rootfs.
- Rootfs Dockerfiles only need to provide language runtimes; they no longer need
  Python just to host the guest agent.

## Operational Notes

- `Dockerfile.firecracker` only contains host-side Firecracker tooling.
- Every rootfs image still needs `/init` and `/usr/local/bin/vjudge-agent`.
- If agent startup fails, check the rootfs image first, not the worker image.

## Related Fixes

1. `send_to_agent` reads Firecracker's `OK <port>` response before sending JSON.
2. The Go agent preserves the JSON metadata keys expected by the Ruby runner.
3. The command wrapper ends in `exec`, so process limits apply to the target
   command rather than a lingering shell process.

## Follow-up Work

- Keep docs and architecture notes aligned with the Go agent.
- Validate rebuilt rootfs images whenever runtime paths move under legacy
  compatibility prefixes.
