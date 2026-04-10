# Execution Flow: API to Firecracker MicroVM

This document outlines the step-by-step lifecycle of a code submission, from the initial API request to its secure execution inside a Firecracker MicroVM and the subsequent cleanup.

## System Architecture Diagram

```mermaid
sequenceDiagram
    participant Client
    participant API as Judge0 Server (Rails)
    participant DB as Postgres
    participant Redis as Redis Queue
    participant Worker as Judge0 Worker (Resque)
    participant Runner as Firecracker Runner (Ruby)
    participant FC as Firecracker Process
    participant VM as MicroVM (Guest OS)
    participant Agent as Python Guest Agent

    Client->>API: POST /submissions (source_code, language_id)
    API->>DB: Create Submission (status: In Queue)
    API->>Redis: Enqueue SandboxJob(submission_id)
    API-->>Client: Return Submission Token
    
    Redis-->>Worker: Pop SandboxJob
    Worker->>DB: Update status to "Processing"
    Worker->>Runner: Initialize SandboxRunner::Firecracker
    
    rect rgb(200, 220, 240)
        Note right of Runner: MicroVM Provisioning
        Runner->>Runner: Create isolated /tmp/workdir
        Runner->>FC: Spawn `firecracker --api-sock /tmp/fc.sock`
        Runner->>FC: PUT /boot-source (vmlinux-5.10 kernel)
        Runner->>FC: PUT /drives (rootfs.ext4)
        Runner->>FC: PUT /vsock (CID 3)
        Runner->>FC: PUT /actions (InstanceStart)
    end
    
    FC->>VM: Boot Linux Kernel & Mount Rootfs
    VM->>Agent: /sbin/init executes vjudge-agent.py
    Note right of Agent: Agent binds to AF_VSOCK port 5000
    
    rect rgb(220, 240, 220)
        Note left of Runner: Secure Execution via Vsock
        Runner->>Agent: CONNECT AF_VSOCK CID 3, Port 5000
        Runner->>Agent: {"action": "ping"}
        Agent-->>Runner: {"status": "ok"}
        
        Runner->>Agent: {"action": "stage", "payload": {source, compiler_opts...}}
        Agent->>VM: Write files to /workspace
        Agent-->>Runner: {"status": "ok"}
        
        Runner->>Agent: {"action": "compile"}
        Agent->>VM: Run compiler (e.g., gcc)
        Agent-->>Runner: {"status": "success"}
        
        Runner->>Agent: {"action": "run", "payload": {limits...}}
        Agent->>VM: fork/exec target binary with RLIMITs
        Agent-->>Runner: {"stdout": "...", "stderr": "...", "metadata": {"exitcode": 0}}
    end
    
    rect rgb(240, 200, 200)
        Note right of Runner: Teardown & Cleanup
        Runner->>Agent: {"action": "shutdown"}
        Agent->>VM: exit(0)
        VM-->>FC: Halt system
        FC-->>Runner: Process exits
        Runner->>Runner: rm -rf /tmp/workdir
    end
    
    Runner-->>Worker: Return Execution Result
    Worker->>DB: Update Submission (status: Accepted, time, memory)
```

## Step-by-Step Execution Logic

### 1. Request Ingestion (Rails API)
1. A user sends a `POST /submissions` request containing `source_code` and `language_id`.
2. The Puma web server (Rails API) validates the input.
3. The submission is saved to the PostgreSQL database with the status `In Queue`.
4. A Resque job (`SandboxJob`) is pushed to the Redis queue, containing the submission ID.
5. Provide the submission token to the client.

### 2. Job Scheduling (Resque Worker)
1. The **Worker Container** runs a Resque polling process that continuously checks Redis for new jobs.
2. It dequeues the `SandboxJob` and marks the submission status as `Processing` in the database.
3. The job initializes a `SandboxRunner::Firecracker` instance, responsible for managing the isolated execution.

### 3. MicroVM Provisioning (Firecracker Runner)
1. **Workspace Setup:** A unique, temporary workspace (e.g., `/tmp/judge0-fc-<UUID>`) is created for this specific execution to store Unix sockets and config files.
2. **Process Spawn:** The Ruby runner spawns a new `firecracker` background process bound to a unique API socket in the workspace (`/tmp/fc.sock`).
3. **Language Environment Selection:** 
   - The proper execution environment is defined in the codebase inside `app/services/sandbox_runner/firecracker.rb` via the `LANGUAGE_ROOTFS_MAP` constant.
   - Based on the submission's `language_id` (e.g., 71 for Python 3), the system selects an optimized filesystem (e.g., `rootfs-python.ext4`). If no mapping exists for the ID, it falls back to the generic `rootfs-all.ext4`.
4. **Configuration (Machine API):** 
   - Uses `curl` against the Firecracker API socket to configure the VM.
   - Attaches the `/opt/firecracker/kernels/vmlinux-5.10.bin` (modern kernel with vsock/virtio support).
   - Mounts the dynamically selected read-only `rootfs` from the step above as the root drive to prevent modifying the base image.
   - Configures the `vsock` device (Virtio Socket) allowing host-to-guest communication securely without network tap interfaces.
5. **Boot:** The runner calls the `InstanceStart` action to boot the MicroVM immediately.

### 4. Agent Initialization (Guest OS)
1. The Firecracker kernel boots in `~50-100ms`, immediately launching the `init` script defined in the rootfs.
2. The init script launches `vjudge-agent.py` (our Python 2.7 secure daemon).
3. The agent binds directly to `AF_VSOCK` at port `5000` via raw `ctypes` (bypassing stdlib limitations) and waits for instructions.

### 5. Secure Execution Protocol
The worker host communicates synchronously over the vsock:
1. **Handshake (`ping`):** The host explicitly waits for the Firecracker `OK <port>` handshake, then sends a `ping` JSON payload payload.
2. **File Staging (`stage`):** Host sends the source code and configuration. The guest agent decodes the JSON and writes the required files to the in-memory `/workspace` directory.
3. **Compilation (`compile`):** The guest agent invokes the compiler (e.g., GCC, Python syntax check). If it fails, execution halts early.
4. **Execution (`run`):** The guest agent executes the compiled binary or script. 
   - **Resource Limits:** Before executing the untrusted code, the agent applies strict kernel `RLIMITs` (CPU time, MEMORY limit, NPROC, FILES) via Python's `resource` and `preexec_fn`.
   - **TLE Mitigation:** Modifies signal handlers explicitly (e.g., `signal.signal(signal.SIGXCPU, signal.SIG_DFL)`) so forced kill events trace accurately.
5. **Output Delivery:** The guest agent reads `stdout`, `stderr`, and runtime metrics (exit code, time spent), packages them into JSON, and writes it back over the vsock connection.

### 6. Sandbox Teardown
1. The ruby host receives the final execution metrics and sends a `{"action": "shutdown"}` command.
2. The Python agent gracefully halts (`exit(0)`), causing the kernel to panic gracefully and triggering Firecracker to shut down the VM process entirely.
3. The Ruby runner cleans up all dangling named sockets and the temporary `/tmp/judge0-fc-<UUID>` workspace directory.

### 7. Resolution & Storage
1. The worker parses the guest output and maps the exit status (Accept, TLE, NZEC, Memory Limit Exceeded).
2. The final metrics are committed back to Postgres.
3. Callbacks or Webhooks are fired back to external listeners.

---

## ⚡ Performance & Security Improvements: Firecracker vs. Containers

By transitioning from the traditional container-based `isolate` execution to Firecracker MicroVMs, the architecture gains substantial performance and security boosts:

1. **Near-Instant Boot Times:** Unlike traditional VMs that take seconds to initialize, Firecracker strips out legacy hardware emulation. This allows the microVM (and the Linux kernel) to cold-boot in **~50 to 100 milliseconds**, yielding startup times practically indistinguishable from Docker containers.
2. **True Hardware Isolation:** Containers share the host's Linux kernel. A zero-day kernel exploit in a container compromises the entire worker node. Firecracker maps directly to KVM, provisioning strict hardware barriers for each submission. Untrusted code executes in a truly hostile-proof environment.
3. **Extremely Low Memory Footprint:** Firecracker adds merely ~5MB of memory overhead per execution environment. Thousands of microVMs can be spun up on a single bare-metal host simultaneously, maintaining extreme multi-tenant density previously only possible with containers.
4. **Optimized I/O via Vsock:** Traditional container networking involves heavy virtual ethernet (veth) pairs and bridge routing. Firecracker entirely bypasses the network stack. Host-to-guest communication flows through Virtio Sockets (`AF_VSOCK`), acting essentially like localized named pipes, cutting network latency to near zero.
5. **Surgical Storage Footprints:** Instead of hauling a monolithic 4GB+ Docker container holding every installed programming language, we dynamically attach granular, language-specific `.ext4` block devices (e.g., pulling a minimal 700MB Python environment). This radically speeds up local cache loads and disk mounting operations.