# frozen_string_literal: true

require "net/http"
require "json"
require "timeout"
require "securerandom"
require "fileutils"
require "monitor"
require_relative "snapshot_cache"

# =============================================================================
# SandboxRunner::Firecracker — runs code inside Firecracker MicroVMs.
#
# Architecture:
#   Host (worker container)                  Guest (MicroVM)
#   ┌────────────────────┐                  ┌────────────────────┐
#   │  FirecrackerRunner  │ ── vsock:5000 ──▶│  vjudge-agent      │
#   │  (this file)        │                  │  (Go, PID1)        │
#   │                     │ ◀── response ─── │                    │
#   └────────────────────┘                  └────────────────────┘
#
# Snapshot/Restore with dynamic vsock + TTL cache:
#   DISK (permanent):  /opt/firecracker/snapshots/{group}/
#     state.snap + memory.snap + rootfs.master.ext4 — survives restarts
#
#   TMPFS (hot cache): /tmp/firecracker-snapshots/{group}/
#     Loaded on demand from disk, evicted after SNAPSHOT_CACHE_TTL idle
#
#   PER SUBMISSION (fast path):
#     1. ensure_cached(group) → load from disk to tmpfs if needed
#     2. Copy rootfs.master.ext4 → vm_workdir/rootfs.ext4 (per-VM, outside lock)
#     3. flock(group) → symlink rootfs.ext4 + restore VM + rename vsock → unlock
#     4. VM runs independently (own rootfs FD, own vsock socket)
#     5. Vsock: reset → stage → compile → run → collect
#     6. Shutdown → cleanup
#
#   Lock hold time: ~150ms (restore only), NOT the full VM lifetime.
#   This allows unlimited concurrent VMs per group.
#
# Cold-boot fallback:
#   If snapshot does not exist on disk or in cache, falls back to the
#   original cold-boot path automatically. No configuration needed.
#
# Requirements on the worker host:
#   - /dev/kvm access (Firecracker needs KVM)
#   - firecracker binary in PATH
#   - vmlinux kernel at FIRECRACKER_KERNEL_PATH
#   - rootfs images at FIRECRACKER_ROOTFS_DIR
#   - snapshot cache dir at FIRECRACKER_SNAPSHOT_DIR (tmpfs, writable)
#   - snapshot disk dir at FIRECRACKER_SNAPSHOT_DISK_DIR (persistent, writable)
# =============================================================================
module SandboxRunner
  class Firecracker < Base
    VSOCK_PORT         = 5000
    AGENT_TIMEOUT      = 30   # seconds to wait for a single agent call
    BOOT_TIMEOUT       = 60   # seconds to wait for agent after cold boot
    RESTORE_TIMEOUT    = 10   # seconds to wait for agent after snapshot restore

    FC_BINARY          = ENV.fetch("FIRECRACKER_BINARY", "firecracker")
    FC_KERNEL_PATH     = ENV.fetch("FIRECRACKER_KERNEL_PATH", "/opt/firecracker/kernels/vmlinux.bin")
    FC_ROOTFS_DIR      = ENV.fetch("FIRECRACKER_ROOTFS_DIR", "/opt/firecracker/rootfs")
    FC_WORKDIR         = ENV.fetch("FIRECRACKER_WORKDIR", "/tmp/firecracker-vms")
    FC_VM_ROOTFS_DIR   = ENV.fetch("FIRECRACKER_VM_ROOTFS_DIR", "/opt/firecracker/vm-rootfs")
    FC_SNAPSHOT_DIR    = ENV.fetch("FIRECRACKER_SNAPSHOT_DIR", "/tmp/firecracker-snapshots")
    FC_SNAPSHOT_DISK_DIR = ENV.fetch("FIRECRACKER_SNAPSHOT_DISK_DIR", "/opt/firecracker/snapshots")

    # Max concurrent VMs per language group. Prevents one language from hogging
    # all workers. E.g. with 28 workers and 4 groups, set to 10 so each group
    # can use at most 10 workers, leaving capacity for others.
    MAX_VMS_PER_GROUP  = ENV.fetch("MAX_VMS_PER_GROUP", "10").to_i

    # Shared snapshot cache: disk for persistence, tmpfs for fast restore, TTL for eviction.
    SNAPSHOT_CACHE = SnapshotCache.new(
      disk_dir:  FC_SNAPSHOT_DISK_DIR,
      cache_dir: FC_SNAPSHOT_DIR,
      ttl:       ENV.fetch("SNAPSHOT_CACHE_TTL", "300").to_i
    )

    # Map language groups to rootfs images
    LANGUAGE_ROOTFS_MAP = {
      "gcc"    => %w[45 48 49 50 52 53 54 59],
      "beam"   => %w[57 58],
      "scripting" => %w[46 64 68 72 82 85],
      "python" => %w[70 71],
      "jvm"    => %w[62],
      "node"   => %w[63 74],
      "all"    => nil
    }.freeze

    attr_reader :vm_id, :socket_path, :vm_workdir, :fc_pid,
                :guest_stdout, :guest_stderr, :guest_metadata,
                :rootfs_group

    def initialize_sandbox
      @vm_id       = "vm-#{submission.id}-#{SecureRandom.hex(4)}"
      @vm_workdir  = File.join(FC_WORKDIR, vm_id)
      @vm_rootfs_dir = File.join(FC_VM_ROOTFS_DIR, vm_id)
      @socket_path = File.join(vm_workdir, "firecracker.sock")

      FileUtils.mkdir_p(vm_workdir)
      FileUtils.mkdir_p(@vm_rootfs_dir)

      @rootfs_group = resolve_rootfs_group

      # Marker so the metrics reporter can tally live VMs per language group.
      # Removed automatically when vm_workdir is torn down.
      File.write(File.join(vm_workdir, "group"), @rootfs_group) rescue nil

      # Acquire a per-group concurrency slot (flock-based, cross-process safe).
      # Blocks if all MAX_VMS_PER_GROUP slots for this group are taken.
      @group_slot_fh, @group_slot_id = acquire_group_slot(@rootfs_group)

      # Ensure the group's snapshot is in tmpfs cache (loads from disk if needed)
      cached_path = SNAPSHOT_CACHE.ensure_cached(@rootfs_group)

      if cached_path
        # Acquire the restore lock BEFORE copying rootfs so the evictor cannot
        # delete the snapshot directory in the window between ensure_cached and
        # the lock acquisition inside restore_vm (~1-2s for a 300MB cp).
        restore_lock_fh = File.open(
          File.join(cached_path, ".restore.lock"),
          File::RDWR | File::CREAT, 0644
        )
        restore_lock_fh.flock(File::LOCK_EX)

        # Copy rootfs to per-VM dir on DISK (not tmpfs — 28 × 300MB would blow the tmpfs budget).
        # Firecracker uses this as a writable block device; disk speed is fine.
        @vm_rootfs = File.join(@vm_rootfs_dir, "rootfs.ext4")
        system("cp", "--reflink=auto", File.join(cached_path, "rootfs.master.ext4"), @vm_rootfs)

        restore_vm(restore_lock_fh)   # passes pre-acquired lock; flock released inside restore_vm
      else
        # Fallback: cold boot (happens if snapshot hasn't been created yet)
        @rootfs_path = resolve_rootfs
        rootfs_copy  = File.join(@vm_rootfs_dir, "rootfs.ext4")
        system("cp", "--reflink=auto", @rootfs_path, rootfs_copy)
        @rootfs_path = rootfs_copy
        start_vm
        wait_for_agent(BOOT_TIMEOUT)
      end
    end

    def stage_files
      # Reset /sandbox inside the VM so we start clean (important for restored VMs)
      send_to_agent("reset", {})

      @staged_files = {}

      unless submission.is_project
        @staged_files[submission.language.source_file.to_s] = submission.source_code
      end

      @staged_files["stdin.txt"] = submission.stdin.to_s

      if submission.additional_files?
        @staged_files["additional_files.zip"] = submission.additional_files
      end

      send_to_agent("stage", {
        files: @staged_files.transform_values { |v| Base64.strict_encode64(v.to_s) },
        has_archive: submission.additional_files? ? true : false
      })
    end

    def compile
      return :success unless needs_compilation?

      if submission.is_project
        compile_cmd = "/bin/bash compile.sh"
      else
        compiler_options = submission.compiler_options.to_s.strip
                            .encode("UTF-8", invalid: :replace)
                            .gsub(/[$&;<>|`]/, "")
        if submission.language.id.to_s == "67" && !compiler_options.include?("-FD")
          compiler_options = [compiler_options, "-FD/usr/bin"].reject(&:empty?).join(" ")
        end
        if submission.language.id.to_s == "74" && !compiler_options.include?("--skipLibCheck")
          compiler_options = [compiler_options, "--skipLibCheck"].reject(&:empty?).join(" ")
        end
        compile_cmd = submission.language.compile_cmd % compiler_options
      end

      result = send_to_agent("compile", {
        command: compile_cmd,
        cpu_time_limit: Config::MAX_CPU_TIME_LIMIT,
        wall_time_limit: Config::MAX_WALL_TIME_LIMIT,
        memory_limit: Config::MAX_MEMORY_LIMIT,
        max_file_size: Config::MAX_MAX_FILE_SIZE
      })

      if result["status"] == "success"
        :success
      else
        submission.compile_output = result["output"]
        submission.compile_output = "Compilation time limit exceeded." if result["meta_status"] == "TO"
        submission.finished_at = DateTime.now
        submission.time = nil
        submission.wall_time = nil
        submission.memory = nil
        submission.stdout = nil
        submission.stderr = nil
        submission.exit_code = nil
        submission.exit_signal = nil
        submission.message = nil
        submission.status = Status.ce
        submission.save
        :failure
      end
    end

    def run
      run_cmd = if submission.is_project
                  "/bin/bash run.sh"
                else
                  command_line_arguments = submission.command_line_arguments.to_s.strip
                                            .encode("UTF-8", invalid: :replace)
                                            .gsub(/[$&;<>|`]/, "")
                  "#{submission.language.run_cmd} #{command_line_arguments}"
                end

      effective_max_file_size = submission.max_file_size
      if submission.language.id.to_s == "58"
        effective_max_file_size = [effective_max_file_size.to_i, 4096].max
      end

      result = send_to_agent("run", {
        command: run_cmd,
        cpu_time_limit: submission.cpu_time_limit,
        cpu_extra_time: submission.cpu_extra_time,
        wall_time_limit: submission.wall_time_limit,
        memory_limit: submission.memory_limit,
        stack_limit: submission.stack_limit,
        max_file_size: effective_max_file_size,
        max_processes: submission.max_processes_and_or_threads,
        enable_network: submission.enable_network,
        redirect_stderr_to_stdout: submission.redirect_stderr_to_stdout
      })

      @guest_stdout   = result["stdout"]
      @guest_stderr   = result["stderr"]
      @guest_metadata = result["metadata"] || {}
    end

    def read_stdout
      content = @guest_stdout.to_s
      content.empty? ? nil : content
    end

    def read_stderr
      content = @guest_stderr.to_s
      content.empty? ? nil : content
    end

    def read_metadata
      meta = parse_metadata(
        @guest_metadata.map { |k, v| "#{k}:#{v}" }.join("\n")
      )

      # The Go guest agent launches commands via `/bin/bash -lc` but ends the
      # wrapper script with `exec`, so limits should apply to the target process.
      # We still reclassify near-limit non-zero exits as TO to cover hard-limit
      # SIGKILL cases where the kernel reports a generic failure.
      if meta[:status] == "RE"
        cpu_limit = submission.cpu_time_limit.to_f
        elapsed   = meta[:time].to_f
        if cpu_limit > 0 && elapsed >= cpu_limit * 0.9
          meta[:status] = "TO"
        end
      end

      meta
    end

    def cleanup(raise_exception: true)
      stop_vm
      # Remove per-VM vsock socket (lives in snap_dir, not vm_workdir)
      FileUtils.rm_f(@vsock_path) if @vsock_path
      FileUtils.rm_rf(vm_workdir) if vm_workdir && Dir.exist?(vm_workdir)
      # Remove per-VM rootfs copy (lives on disk volume, not tmpfs)
      FileUtils.rm_rf(@vm_rootfs_dir) if @vm_rootfs_dir && Dir.exist?(@vm_rootfs_dir)
    rescue => e
      raise e if raise_exception
    ensure
      # Release the per-group concurrency slot so another worker can use it
      release_group_slot
      # Touch cache TTL so the snapshot stays warm while submissions are active
      SNAPSHOT_CACHE.touch(@rootfs_group) if @rootfs_group
    end

    # =========================================================================
    # Snapshot management — called externally by the pre-warm script
    # =========================================================================

    # Create a snapshot for a given language group (1 snapshot per group).
    # Cold-boots a VM, pauses, snapshots into tmpfs, persists to disk, evicts tmpfs.
    # Safe to call concurrently — uses a file lock so only one process does it.
    # Returns true if created, false if already existed.
    def self.create_snapshot(group_name)
      # Lock on the DISK volume (shared across containers), not the per-container
      # tmpfs. Without this, two worker containers starting simultaneously both
      # see "not on disk" and both cold-boot + write the same snapshot files,
      # corrupting state.snap / memory.snap.
      lock_path = File.join(FC_SNAPSHOT_DISK_DIR, "#{group_name}.lock")
      FileUtils.mkdir_p(File.dirname(lock_path))

      File.open(lock_path, File::RDWR | File::CREAT, 0644) do |f|
        f.flock(File::LOCK_EX)

        # Skip if already on disk (survives container restarts)
        if SNAPSHOT_CACHE.on_disk?(group_name)
          puts "[Snapshot] #{group_name}: already on disk, skipping."
          return false
        end

        puts "[Snapshot] #{group_name}: creating (cold boot)..."
        snap_dir = File.join(FC_SNAPSHOT_DIR, group_name)
        runner = new_for_snapshot(group_name)
        runner.send(:do_create_snapshot, snap_dir)

        # Persist from tmpfs to disk, then evict from tmpfs.
        # Prewarm creates many groups sequentially — tmpfs may not hold them all.
        SNAPSHOT_CACHE.persist_to_disk(group_name)
        SNAPSHOT_CACHE.evict(group_name)

        puts "[Snapshot] #{group_name}: done → disk: #{FC_SNAPSHOT_DISK_DIR}/#{group_name}"
        true
      rescue => e
        SNAPSHOT_CACHE.evict(group_name)
        raise e
      end
    end

    def self.snapshot_ready_for_group?(group_name)
      SNAPSHOT_CACHE.on_disk?(group_name)
    end

    # Build a throwaway runner instance for snapshot creation.
    private_class_method def self.new_for_snapshot(group_name)
      rootfs_src = File.join(FC_ROOTFS_DIR, "rootfs-#{group_name}.ext4")
      raise "No rootfs found for group #{group_name}: #{rootfs_src}" unless File.exist?(rootfs_src)

      snap_dir     = File.join(FC_SNAPSHOT_DIR, group_name)
      # Firecracker bakes rootfs path into state.snap as snap_dir/rootfs.ext4.
      # After snapshot, we rename to rootfs.master.ext4 (the template).
      # At restore time, a per-VM symlink at rootfs.ext4 tricks Firecracker.
      snap_rootfs  = File.join(snap_dir, "rootfs.ext4")

      FileUtils.mkdir_p(snap_dir)
      system("cp", "--reflink=auto", rootfs_src, snap_rootfs)

      snap_vm_id   = "snap-#{group_name}-#{SecureRandom.hex(4)}"
      snap_workdir = File.join(FC_WORKDIR, snap_vm_id)
      snap_socket  = File.join(snap_workdir, "firecracker.sock")
      # vsock lives in snap_dir during cold-boot so the path is baked into state.snap
      snap_vsock   = File.join(snap_dir, "vsock.sock")

      FileUtils.mkdir_p(snap_workdir)

      runner = allocate
      runner.instance_variable_set(:@rootfs_group,  group_name)
      runner.instance_variable_set(:@vm_id,         snap_vm_id)
      runner.instance_variable_set(:@vm_workdir,    snap_workdir)
      runner.instance_variable_set(:@socket_path,   snap_socket)
      runner.instance_variable_set(:@rootfs_path,   snap_rootfs)
      runner.instance_variable_set(:@snap_vsock,    snap_vsock)
      runner
    end

    private

    # =========================================================================
    # Snapshot instance methods
    # =========================================================================

    def snap_dir
      File.join(FC_SNAPSHOT_DIR, @rootfs_group)
    end

    # Acquire one of MAX_VMS_PER_GROUP flock slots for the given group.
    # Uses numbered lock files — works across forked Resque processes.
    # Returns [file_handle, slot_id] immediately if a slot is free, blocks if all are taken.
    def acquire_group_slot(group)
      slot_dir = File.join(FC_SNAPSHOT_DIR, group)
      FileUtils.mkdir_p(slot_dir)

      # Try non-blocking on each slot — grab the first free one
      MAX_VMS_PER_GROUP.times do |i|
        fh = File.open(File.join(slot_dir, ".vm_slot.#{i}.lock"), File::RDWR | File::CREAT, 0644)
        if fh.flock(File::LOCK_EX | File::LOCK_NB)
          return [fh, i]
        end
        fh.close
      end

      # All slots taken — block on a random one to distribute waiters evenly
      slot = rand(MAX_VMS_PER_GROUP)
      fh = File.open(File.join(slot_dir, ".vm_slot.#{slot}.lock"), File::RDWR | File::CREAT, 0644)
      fh.flock(File::LOCK_EX)  # blocks until released
      [fh, slot]
    end

    # Release the per-group concurrency slot held by this VM.
    def release_group_slot
      if @group_slot_fh
        @group_slot_fh.flock(File::LOCK_UN)
        @group_slot_fh.close
        @group_slot_fh = nil
      end
    end

    # Create snapshot: cold-boot → wait for agent → pause → snapshot → rename rootfs → stop
    def do_create_snapshot(target_snap_dir)
      FileUtils.mkdir_p(target_snap_dir)

      start_vm
      wait_for_agent(BOOT_TIMEOUT)

      # Pause the VM so its state is consistent
      fc_api_patch("/vm", { state: "Paused" })

      # Dump memory + state
      fc_api_put("/snapshot/create", {
        snapshot_type: "Full",
        snapshot_path: File.join(target_snap_dir, "state.snap"),
        mem_file_path: File.join(target_snap_dir, "memory.snap")
      })

      puts "[Snapshot] Paused and snapshotted VM #{vm_id}"
    ensure
      stop_vm_hard
      # Rename rootfs.ext4 → rootfs.master.ext4 (the read-only template).
      # state.snap has snap_dir/rootfs.ext4 baked in — at restore time we
      # create a symlink at that path pointing to the per-VM writable copy.
      rootfs_orig  = File.join(target_snap_dir, "rootfs.ext4")
      rootfs_master = File.join(target_snap_dir, "rootfs.master.ext4")
      File.rename(rootfs_orig, rootfs_master) if File.exist?(rootfs_orig)
      # Remove the vsock socket left by Firecracker
      FileUtils.rm_f(File.join(target_snap_dir, "vsock.sock"))
      # Only remove the workdir (sockets/logs), NOT the snap_dir which holds the snapshot
      FileUtils.rm_rf(vm_workdir) if vm_workdir && Dir.exist?(vm_workdir)
    end

    # =========================================================================
    # VM lifecycle
    # =========================================================================

    def start_vm
      @fc_pid = spawn(
        FC_BINARY,
        "--api-sock", socket_path,
        "--id", vm_id,
        "--level", "Warning",
        out: File.join(vm_workdir, "fc.log"),
        err: File.join(vm_workdir, "fc.err")
      )

      wait_for_socket(socket_path, timeout: 5)

      fc_api_put("/boot-source", {
        kernel_image_path: FC_KERNEL_PATH,
        boot_args: "console=ttyS0 reboot=k panic=1 init=/init loglevel=3"
      })

      fc_api_put("/drives/rootfs", {
        drive_id: "rootfs",
        path_on_host: @rootfs_path,
        is_root_device: true,
        is_read_only: false
      })

      vcpu_count = 1
      mem_mb = [(submission&.memory_limit.to_i / 1024.0).ceil + 64, 128].max
      mem_mb = [mem_mb, 2048].min

      fc_api_put("/machine-config", {
        vcpu_count: vcpu_count,
        mem_size_mib: mem_mb
      })

      # Use @snap_vsock if set (snapshot creation) so the path survives workdir cleanup.
      # For normal cold-boot fallback, use vm_workdir.
      vsock_uds = @snap_vsock || File.join(vm_workdir, "vsock.sock")
      fc_api_put("/vsock", {
        guest_cid: 3,
        uds_path: vsock_uds
      })

      fc_api_put("/actions", { action_type: "InstanceStart" })

      puts "[FC:#{vm_id}] Cold-booted VM"
    end

    def restore_vm(lock_fh = nil)
      sd = snap_dir
      lock_file = File.join(sd, ".restore.lock")
      rootfs_link = File.join(sd, "rootfs.ext4")
      snap_vsock  = File.join(sd, "vsock.sock")
      # Rename vsock WITHIN snap_dir (same tmpfs) to avoid EXDEV.
      # snap_dir and vm_workdir are on separate tmpfs mounts — rename(2) can't cross them.
      vm_vsock    = File.join(sd, "vsock.#{vm_id}.sock")

      # ── flock-protected critical section (~150ms) ──────────────────────
      # Only one process restores from the same group snapshot at a time.
      # After restore, we rename vsock.sock to per-VM path and release.
      # lock_fh may be pre-acquired by initialize_sandbox (to close the TOCTOU
      # window between ensure_cached and restore_vm); if nil, acquire it here.
      lock_fh ||= begin
        fh = File.open(lock_file, File::RDWR | File::CREAT, 0644)
        fh.flock(File::LOCK_EX)
        fh
      end

      begin
        # Symlink baked rootfs path → per-VM writable copy (on disk volume)
        FileUtils.rm_f(rootfs_link)
        File.symlink(@vm_rootfs, rootfs_link)

        # Remove stale vsock socket from previous restore
        FileUtils.rm_f(snap_vsock)

        # Spawn Firecracker and load snapshot
        @fc_pid = spawn(
          FC_BINARY,
          "--api-sock", socket_path,
          "--id", vm_id,
          "--level", "Warning",
          out: File.join(vm_workdir, "fc.log"),
          err: File.join(vm_workdir, "fc.err")
        )

        wait_for_socket(socket_path, timeout: 5)

        fc_api_put("/snapshot/load", {
          snapshot_path: File.join(sd, "state.snap"),
          mem_backend: {
            backend_type: "File",
            backend_path: File.join(sd, "memory.snap")
          },
          enable_diff_snapshots: false,
          resume_vm: true
        })

        # Wait for Firecracker to bind vsock.sock. The HTTP 204 response can return
        # before the socket file appears on the filesystem (brief async window).
        wait_for_socket(snap_vsock, timeout: 3)

        # Firecracker has opened rootfs.ext4 (via symlink → vm copy) and bound vsock.sock.
        # FDs are now held — we can safely rename vsock and remove the symlink.
        File.rename(snap_vsock, vm_vsock)
        FileUtils.rm_f(rootfs_link)

        puts "[FC:#{vm_id}] Restored from snapshot (group: #{@rootfs_group}, slot: #{@group_slot_id}/#{MAX_VMS_PER_GROUP})"
      ensure
        lock_fh.flock(File::LOCK_UN)
        lock_fh.close
      end
      # ── end critical section ───────────────────────────────────────────

      # VM runs independently now — own rootfs FD, own vsock path
      @vsock_path = vm_vsock

      wait_for_agent(RESTORE_TIMEOUT)
    end

    def stop_vm
      return unless @fc_pid

      begin
        send_to_agent("shutdown", {})
      rescue
        nil
      end

      Process.kill("TERM", @fc_pid)
      Process.wait(@fc_pid)
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end

    # Hard kill without sending shutdown to agent (used during snapshot creation)
    def stop_vm_hard
      return unless @fc_pid

      Process.kill("KILL", @fc_pid)
      Process.wait(@fc_pid)
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    ensure
      @fc_pid = nil
    end

    # =========================================================================
    # Helpers
    # =========================================================================

    def needs_compilation?
      submission.is_project || submission.language.compile_cmd.present?
    end

    def resolve_rootfs_group
      lang_id = submission.language.id.to_s
      group = LANGUAGE_ROOTFS_MAP.find { |_name, ids| ids&.include?(lang_id) }
      group ? group[0] : "all"
    end

    def resolve_rootfs
      group_name = resolve_rootfs_group

      unless group_name == "all"
        rootfs = File.join(FC_ROOTFS_DIR, "rootfs-#{group_name}.ext4")
        return rootfs if File.exist?(rootfs)
      end

      rootfs = File.join(FC_ROOTFS_DIR, "rootfs-all.ext4")
      return rootfs if File.exist?(rootfs)

      rootfs = Dir.glob(File.join(FC_ROOTFS_DIR, "*.ext4")).first
      raise "No rootfs image found in #{FC_ROOTFS_DIR}" unless rootfs
      rootfs
    end

    def wait_for_socket(path, timeout: 5)
      deadline = Time.now + timeout
      until File.exist?(path) || Time.now > deadline
        sleep 0.05
      end
      raise "Firecracker socket did not appear: #{path}" unless File.exist?(path)
    end

    def wait_for_agent(timeout_secs)
      deadline    = Time.now + timeout_secs
      last_error  = nil

      loop do
        result = send_to_agent("ping", {})
        break if result["status"] == "ok"
      rescue => e
        last_error = e
        raise "Guest agent did not respond in #{timeout_secs}s (last: #{e.class}: #{e.message})" if Time.now > deadline
        sleep 0.1
      end
    end

    def fc_api_put(path, body)
      fc_api_request("PUT", path, body)
    end

    def fc_api_patch(path, body)
      fc_api_request("PATCH", path, body)
    end

    def fc_api_request(method, path, body)
      socket   = Net::BufferedIO.new(UNIXSocket.new(socket_path))
      klass    = Net::HTTP.const_get(method.capitalize)
      request  = klass.new(path)
      request["Content-Type"] = "application/json"
      request.body = body.to_json

      request.exec(socket, "1.1", path)
      response = Net::HTTPResponse.read_new(socket)
      response.reading_body(socket, request.response_body_permitted?) {}

      unless response.is_a?(Net::HTTPSuccess)
        raise "Firecracker API #{method} #{path}: #{response.code} #{response.body}"
      end

      response
    end

    def send_to_agent(action, payload)
      # @vsock_path: set to snap_dir/vsock.{vm_id}.sock after snapshot restore (renamed within same tmpfs).
      # @snap_vsock: set to snap_dir/vsock.sock during snapshot creation.
      # Fallback: vm_workdir/vsock.sock for cold-boot path.
      vsock_path = @vsock_path || @snap_vsock || File.join(vm_workdir, "vsock.sock")

      Timeout.timeout(AGENT_TIMEOUT) do
        sock = UNIXSocket.new(vsock_path)
        sock.write("CONNECT #{VSOCK_PORT}\n")

        connect_response = sock.gets
        raise "vsock CONNECT failed: #{connect_response}" unless connect_response&.start_with?("OK")

        request = { action: action, payload: payload }.to_json
        sock.write("#{request.bytesize}\n#{request}")

        length        = sock.gets.to_i
        response_body = sock.read(length)
        sock.close

        JSON.parse(response_body)
      end
    end
  end
end
