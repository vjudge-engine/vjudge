# Technical Backlog & Future Optimizations

This document outlines the strategic backlog for improving the efficiency, security, and throughput of the Firecracker MicroVM integration within the Judge0 architecture.

## 1. MicroVM Snapshotting (Sub-10ms Execution)
**Current State:** Every submission cold-boots a Linux kernel (`vmlinux-5.10.bin`) and mounts the rootfs. While fast (~50-100ms), this still incurs overhead.
**Improvement:** Implement Firecracker's native **Snapshot & Restore** functionality. 
- Boot a clean MicroVM up to the point where the `vjudge-agent` is listening on the vsock.
- Pause the VM and create a memory and state snapshot.
- For new submissions, clone and resume the snapshot directly instead of cold-booting.
- **Impact:** Decreases VM startup time from ~100ms + Agent Initialization to **< 5ms**.

## 2. MicroVM "Warm" Pooling
**Current State:** The Ruby runner spawns a new `firecracker` process on demand upon receiving a job.
**Improvement:** 
- Maintain a pool of 10-20 "warm" MicroVMs per language backgrounded on the worker host, already booted and idling.
- When a Resque worker pops a job, it instantly leases a warm VM, securely executes the vsock payload, and destroys the VM asynchronously after returning the results.
- A background orchestrator continuously replenishes the pool.
- **Impact:** Entirely masks boot latency from the end-user request lifecycle.

## 3. Rewrite Guest Agent in Rust or Go 1.21+
**Current State:** The guest agent is written in Python 2.7 because older Go versions lacked `AF_VSOCK` standard library support. The Python interpreter takes ~300-500ms to initialize inside the VM and inflates the `rootfs` by ~30MB.
**Improvement:** 
- Rewrite `vjudge-agent.py` in **Rust** or use modern **Go 1.21+** (which introduced `golang.org/x/sys/unix` with native vsock support).
- Compile as a standalone, statically linked binary.
- **Impact:** Strips Python from the root filesystems, vastly shrinking disk size, and eliminates interpreter load times. Agent starts instantly when `init` executes.

## 4. Defense-in-Depth with `jailer`
**Current State:** The `firecracker` binary is launched directly by the Ruby runner as a standard process.
**Improvement:** 
- Wrap the Firecracker invocation inside Firecracker's provided `jailer` binary.
- The `jailer` creates an additional, extremely restrictive Linux `chroot`, drops standard privileges, and applies aggressive `seccomp-bpf` packet filtering to the Firecracker process itself.
- **Impact:** Limits blast radius if a catastrophic zero-day KVM breakout occurs from inside the MicroVM.

## 5. Batch Test Case Execution (Pipelining)
**Current State:** For submissions with 10 test cases, Judge0 spins up the MicroVM, runs one test case, spins it down, and loops (or spins up 10 VMs).
**Improvement:** 
- Keep the MicroVM alive for the duration of a single submission's lifecycle.
- Send the `compile` command once over the vsock.
- Stream all 10 test cases consecutively via multiple `run` commands over the same vsock connection to the already-running compiled executable.
- **Impact:** Slashes execution times for multi-test submissions by avoiding repetitive container teardowns and recompilations.

## 6. Granular cgroups Quotas for Worker Stability
**Current State:** The host manages noisy neighbor problems blindly.
**Improvement:** 
- Place each `firecracker` process inside a dedicated `cgroup v2` slice on the host.
- Explicitly rate-limit disk I/O (IOPS) and host memory consumption for the hypervisor process itself.
- **Impact:** Prevents a situation where 50 concurrent Firecracker VMs exhaust the worker node's physical resources and cause host-level Kernel OOM panics.


Smaller rootfs — reduces copy time
VM pool (pre-warmed VMs) — eliminates boot latency entirely
Snapshot/restore — Firecracker supports snapshots of booted VMs












Good — you already have the right optimizations listed. Let me rank them by impact vs implementation risk so you can do them incrementally without breaking anything:

Priority order (safest → most complex)
Step 1 — Snapshot/Restore (highest impact, self-contained)
Why first: No changes to Ruby runner or agent. Pure Firecracker infrastructure change. Completely reversible — if it breaks, fall back to cold boot.


Current:  boot kernel (8s) → agent starts → handle submission → destroy
Snapshot: boot once → snapshot at "agent ready" → restore snapshot (150ms) → handle → destroy
The snapshot is taken after the kernel boots and agent is listening. Each submission restores from that snapshot — gets a clean VM in ~150ms instead of 8s.

Implementation: add create_snapshot and restore_from_snapshot methods to firecracker.rb. The rootfs cp step is replaced by loading from memory snapshot.

Risk: Low. Snapshot files are separate from rootfs. Cold boot path stays intact as fallback.

Step 2 — VM Pool with reset action (high impact, medium complexity)
Why second: Builds on snapshot (restore → checkout from pool). The vjudge-agent.py already handles multiple connections in a loop — it just needs a reset action to wipe /sandbox.


Worker startup → restore N VMs from snapshot → pool ready
Submission arrives → checkout VM from pool → reset /sandbox → compile/run → return to pool
Background thread → replenish pool as VMs are consumed
Risk: Medium. Requires thread-safe pool management in Ruby. Pool lives per-worker-process, not globally.

Step 3 — Rewrite agent in Go 1.21+ (medium impact, self-contained)
Why third: Go 1.21+ has golang.org/x/sys/unix with vsock support. Eliminates Python interpreter startup (~300-500ms) and shrinks rootfs by ~30MB. Pure swap — same protocol, same behavior, just faster and smaller.

Risk: Low. Protocol doesn't change. Ruby runner doesn't change. Can test side by side.

Step 4 — cgroup v2 quotas on host (stability, not speed)
Why fourth: Prevents 50 concurrent VMs from OOM-killing the host. Not a speed win but critical for production stability at high concurrency.

Risk: Low. Additive only — just adds resource limits to the FC process.

Step 5 — jailer (security hardening, last)
Why last: Changes how Firecracker is launched, affects filesystem paths, requires root/setuid setup. High operational complexity. Only matters if you're running untrusted public submissions.

Risk: High. Can break the entire worker if misconfigured.

What to do right now
Start with Step 1 (snapshots). It gives you ~50x boot speedup (8s → 150ms) with zero changes to the agent or Ruby runner logic. Want me to implement the snapshot/restore flow in firecracker.rb?