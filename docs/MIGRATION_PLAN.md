# Firecracker Execution Flow and Migration Concepts

This document captures the full runtime flow and the main concepts currently used in this project: language groups, group slots, snapshot cache TTL, limit-breach behavior, and fallback paths.

## 1. End-to-End Runtime Flow

```text
Client submits code
      |
      v
+-------------------------------------------+
| Rails API: validate + insert submission   |
| status = In Queue                         |
+-------------------------------------------+
      |
      v
+-------------------------------------------+
| Redis enqueue: SandboxJob(submission_id)  |
+-------------------------------------------+
      |
      v
+-------------------------------------------+
| Worker dequeues job                       |
| status = Processing                       |
+-------------------------------------------+
      |
      v
+-------------------------------------------+
| Resolve language group                    |
| gcc / python / jvm / node / all           |
+-------------------------------------------+
      |
      v
+-------------------------------------------+
| Acquire group slot lock                   |
| slot = 0..MAX_VMS_PER_GROUP-1             |
+-------------------------------------------+
      |
      v
+-------------------------------------------+
| Snapshot in tmpfs cache?                  |
+-------------------+-----------------------+
                |Yes                    |No
                v                       v
      +------------------------+   +----------------------------+
      | Use cached snapshot    |   | Load snapshot disk->tmpfs  |
      +------------------------+   +----------------------------+
                \                 /
                 \               /
                  v             v
            +----------------------------+
            | Copy rootfs.master -> per  |
            | VM writable rootfs.ext4    |
            +----------------------------+
                       |
                       v
            +----------------------------+
            | Restore VM from snapshot   |
            +----------------------------+
                       |
                       v
            +----------------------------+
            | vsock protocol             |
            | reset -> stage -> compile  |
            | -> run -> collect          |
            +----------------------------+
                       |
                       v
            +----------------------------+
            | Save results + cleanup     |
            | release slot + touch TTL   |
            +----------------------------+
```

## 2. Group and Slot Model

### What is a group?

A group is the runtime/rootfs family chosen from `language_id`:

- `gcc` for C/C++/asm family
- `python` for Python 2/3
- `jvm` for Java
- `node` for Node.js
- `all` as fallback

### What is a slot?

Slot is a concurrency token per group, enforced via flock files:

- Env: `MAX_VMS_PER_GROUP` (example: `5`)
- Slot IDs are `0..4`
- Log format: `slot: X/5`

This means VM used slot `X` in a pool of `5` for that group.

```text
Per-group slot pool (MAX_VMS_PER_GROUP = 5)

group: python

slot 0  [LOCK FILE .vm_slot.0.lock]  <- may be reused many times
slot 1  [LOCK FILE .vm_slot.1.lock]
slot 2  [LOCK FILE .vm_slot.2.lock]
slot 3  [LOCK FILE .vm_slot.3.lock]
slot 4  [LOCK FILE .vm_slot.4.lock]

Log example: "slot: 0/5" means index 0 out of total 5 slots
```

### Why slot 0 may repeat

Repeated `slot: 0/5` is normal when:

- load is low or bursty
- slot `0` is freed quickly and reused
- no long queue for that group

## 3. Snapshot Cache with TTL

The snapshot cache has two tiers:

1. Disk (persistent): `/opt/firecracker/snapshots/{group}`
2. Tmpfs hot cache (fast): `/tmp/firecracker-snapshots/{group}`

Each group snapshot directory contains:

- `state.snap`
- `memory.snap`
- `rootfs.master.ext4`

TTL behavior:

- Env: `SNAPSHOT_CACHE_TTL` (default `300` seconds)
- Idle group snapshots are evicted from tmpfs
- Next use auto-loads snapshot from disk
- Access refresh happens via `touch(group)` on cleanup

```text
DISK (persistent)
/opt/firecracker/snapshots/<group>/
      |
      | load on demand
      v
TMPFS (hot)
/tmp/firecracker-snapshots/<group>/
      |
      | requests continue -> touch timestamp
      v
idle >= TTL
      |
      v
evict from tmpfs (RAM freed)
      |
      v
next request -> load from disk again
```

## 4. Restore Critical Section

Restore uses a short flock-protected section per group:

1. Create symlink `rootfs.ext4 -> per-VM writable copy`
2. `PUT /snapshot/load`
3. Wait for `vsock.sock`
4. Rename to `vsock.<vm_id>.sock`
5. Remove symlink
6. Unlock

Important: lock hold is short (restore window), not full VM lifetime.

## 5. Limits and Limit-Breach Mapping

Execution limits include:

- CPU time limit
- Extra CPU time
- Wall time limit
- Memory limit
- Stack limit
- Max file size
- Max processes/threads

Status mapping used by runner/agent:

- normal exit -> `OK`
- CPU/wall timeout -> `TO` (Time Limit Exceeded)
- output/file-size overflow -> `OL`
- signal crashes -> `SG`
- non-zero runtime failure -> `RE`
- compile failure -> `CE`

Additional rule:

- if metadata returns `RE` but elapsed time is near CPU limit, host reclassifies to `TO`

## 6. Cold-Boot Fallback

If no snapshot is available for group:

1. copy rootfs image
2. configure Firecracker (`boot-source`, `drives`, `machine-config`, `vsock`)
3. start VM and wait for agent

This path keeps service functional even before snapshots are prepared.

## 7. Interpreting Common Logs

### Normal logs

- `[FC:vm-...] Restored from snapshot (group: ..., slot: X/5)`
- `[SnapshotCache] Loaded <group> from disk to cache`

### Problem logs

- `No space left on device` while copying snapshot/rootfs files

This indicates tmpfs/disk exhaustion and may cause partial snapshot artifacts.

## 8. Practical Troubleshooting Flow

```text
Restore issue detected
    |
    +--> Check disk/tmpfs free space
    |
    +--> Check snapshot files exist for group
    |
    +--> Check cache load log appears after TTL eviction
    |
    +--> Check slot contention (all slots busy)
    |
    +--> Verify Firecracker socket and agent ping timeout paths
```

## 9. Key Concepts Used in This Project

- Grouped runtime snapshots (`gcc/python/jvm/node/all`)
- Slot-based per-group concurrency (`MAX_VMS_PER_GROUP`)
- Disk + tmpfs two-tier snapshot cache
- TTL-based cache eviction (`SNAPSHOT_CACHE_TTL`)
- Cross-process safety with flock locks
- Snapshot restore fast path with cold-boot fallback
- Vsock guest-agent protocol (`reset`, `stage`, `compile`, `run`, `shutdown`)
- Host-side status normalization for edge timeout cases