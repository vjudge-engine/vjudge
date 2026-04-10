# frozen_string_literal: true

require "net/http"
require "json"
require "timeout"
require "securerandom"
require "fileutils"
require "monitor"

# =============================================================================
# SandboxRunner::Firecracker — runs code inside Firecracker MicroVMs.
#
# Architecture:
#   Host (worker container)                  Guest (MicroVM)
#   ┌────────────────────┐                  ┌────────────────────┐
#   │  FirecrackerRunner  │ ── vsock:5000 ──▶│  vjudge-agent      │
#   │  (this file)        │                  │  (Python, PID1)    │
#   │                     │ ◀── response ─── │                    │
#   └────────────────────┘                  └────────────────────┘
#
# Snapshot/Restore flow:
#   ONE TIME per language group (at worker startup via pre-warm script):
#     cold-boot VM → wait for agent → pause → snapshot → stop
#
#   PER SUBMISSION (fast path, ~150ms instead of 8s):
#     restore from snapshot → reset /sandbox → stage → compile → run → destroy
#
# Cold-boot fallback:
#   If snapshot does not exist, falls back to the original cold-boot path
#   automatically. No configuration needed.
#
# Requirements on the worker host:
#   - /dev/kvm access (Firecracker needs KVM)
#   - firecracker binary in PATH
#   - vmlinux kernel at FIRECRACKER_KERNEL_PATH
#   - rootfs images at FIRECRACKER_ROOTFS_DIR
#   - snapshot dir at FIRECRACKER_SNAPSHOT_DIR (writable)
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
    FC_SNAPSHOT_DIR    = ENV.fetch("FIRECRACKER_SNAPSHOT_DIR", "/tmp/firecracker-snapshots")

    # Per-group mutexes — Firecracker bakes the vsock UDS path into the snapshot,
    # and PUT/PATCH /vsock is not supported after VM load. The vsock socket lives
    # at snap_dir/vsock.sock and cannot be remapped. We serialize restores within
    # the same group so only one VM at a time binds that socket. The restore itself
    # completes in ~150ms, so queuing is negligible in practice.
    GROUP_MUTEXES = Hash.new { |h, k| h[k] = Monitor.new }

    # Map language groups to rootfs images
    LANGUAGE_ROOTFS_MAP = {
      "gcc"    => %w[45 48 49 50 52 53 54],
      "python" => %w[70 71],
      "jvm"    => %w[62],
      "node"   => %w[63 74],
      "all"    => nil
    }.freeze

    attr_reader :vm_id, :socket_path, :vm_workdir, :fc_pid,
                :guest_stdout, :guest_stderr, :guest_metadata

    def initialize_sandbox
      @vm_id       = "vm-#{submission.id}-#{SecureRandom.hex(4)}"
      @vm_workdir  = File.join(FC_WORKDIR, vm_id)
      @socket_path = File.join(vm_workdir, "firecracker.sock")

      FileUtils.mkdir_p(vm_workdir)

      @rootfs_group = resolve_rootfs_group

      if snapshot_ready?(@rootfs_group)
        # Acquire the per-group mutex and hold it until cleanup.
        # Firecracker bakes snap_dir/vsock.sock into the snapshot; we cannot remap
        # it after load, so only one restored VM per group may be alive at a time.
        @group_mutex = GROUP_MUTEXES[@rootfs_group]
        @group_mutex.mon_enter
        restore_vm   # ~150ms
      else
        # Fallback: cold boot (happens if pre-warm hasn't run yet)
        @rootfs_path = resolve_rootfs
        rootfs_copy  = File.join(vm_workdir, "rootfs.ext4")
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

      result = send_to_agent("run", {
        command: run_cmd,
        cpu_time_limit: submission.cpu_time_limit,
        cpu_extra_time: submission.cpu_extra_time,
        wall_time_limit: submission.wall_time_limit,
        memory_limit: submission.memory_limit,
        stack_limit: submission.stack_limit,
        max_file_size: submission.max_file_size,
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

      # The guest agent runs the process via shell=True, so RLIMIT_CPU applies to
      # the shell, not the child. When the CPU limit fires, the shell exits with
      # a non-zero code (not SIGXCPU), so the agent returns status=RE. Reclassify
      # it as TO when elapsed CPU time is close to the cpu_time_limit.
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
      FileUtils.rm_rf(vm_workdir) if vm_workdir && Dir.exist?(vm_workdir)
    rescue => e
      raise e if raise_exception
    ensure
      # Release the per-group mutex acquired in initialize_sandbox (restore path only)
      @group_mutex&.mon_exit
      @group_mutex = nil
    end

    # =========================================================================
    # Snapshot management — called externally by the pre-warm script
    # =========================================================================

    # Create a snapshot for a given language group.
    # Safe to call concurrently — uses a file lock so only one process does it.
    # Returns true if snapshot was created, false if it already existed.
    def self.create_snapshot(group_name)
      snap_dir  = File.join(FC_SNAPSHOT_DIR, group_name)
      lock_path = "#{snap_dir}.lock"

      FileUtils.mkdir_p(File.dirname(lock_path))

      File.open(lock_path, File::RDWR | File::CREAT, 0644) do |f|
        f.flock(File::LOCK_EX)

        if snapshot_files_exist?(snap_dir)
          puts "[Snapshot] #{group_name}: already exists, skipping."
          return false
        end

        puts "[Snapshot] #{group_name}: creating (cold boot)..."
        runner = new_for_snapshot(group_name)
        runner.send(:do_create_snapshot, snap_dir)
        puts "[Snapshot] #{group_name}: done → #{snap_dir}"
        true
      end
    end

    def self.snapshot_ready_for_group?(group_name)
      snap_dir = File.join(FC_SNAPSHOT_DIR, group_name)
      snapshot_files_exist?(snap_dir)
    end

    private_class_method def self.snapshot_files_exist?(snap_dir)
      File.exist?(File.join(snap_dir, "state.snap")) &&
        File.exist?(File.join(snap_dir, "memory.snap"))
    end

    # Build a throwaway runner instance for snapshot creation
    private_class_method def self.new_for_snapshot(group_name)
      # Find a rootfs for this group
      rootfs_src = if group_name == "all"
                     File.join(FC_ROOTFS_DIR, "rootfs-all.ext4")
                   else
                     File.join(FC_ROOTFS_DIR, "rootfs-#{group_name}.ext4")
                   end

      raise "No rootfs found for group #{group_name}: #{rootfs_src}" unless File.exist?(rootfs_src)

      snap_dir     = File.join(FC_SNAPSHOT_DIR, group_name)
      # The rootfs for snapshot boot lives permanently inside the snapshot dir.
      # Firecracker bakes this path into state.snap, so restore MUST use the same path.
      snap_rootfs  = File.join(snap_dir, "rootfs.ext4")

      FileUtils.mkdir_p(snap_dir)
      system("cp", "--reflink=auto", rootfs_src, snap_rootfs)

      snap_vm_id   = "snap-#{group_name}-#{SecureRandom.hex(4)}"
      snap_workdir = File.join(FC_WORKDIR, snap_vm_id)
      snap_socket  = File.join(snap_workdir, "firecracker.sock")
      # vsock also lives in snap_dir so it survives workdir cleanup.
      # On restore, Firecracker binds snap_dir/vsock.sock initially,
      # then we PATCH /vsock to move it to the per-VM workdir.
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

    def snapshot_ready?(group_name)
      self.class.snapshot_ready_for_group?(group_name)
    end

    def snap_dir
      File.join(FC_SNAPSHOT_DIR, @rootfs_group)
    end

    # Create snapshot: cold-boot → wait for agent → pause → snapshot → stop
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
      # Remove the vsock socket left by Firecracker — restore_vm will also do this,
      # but cleaning up here avoids confusion if pre-warm is inspected manually.
      FileUtils.rm_f(File.join(target_snap_dir, "vsock.sock"))
      # Only remove the workdir (sockets/logs), NOT the snap_dir which holds rootfs.ext4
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

    def restore_vm
      # Caller (initialize_sandbox) already holds the per-group mutex.
      # Firecracker bakes snap_dir/vsock.sock into the snapshot — cannot be remapped.
      snap_vsock = File.join(snap_dir, "vsock.sock")

      # Remove any leftover socket file (socket, symlink, or regular file).
      # File.exist? returns false for dangling symlinks and some socket types,
      # so use rm_f which is unconditional and doesn't raise if absent.
      FileUtils.rm_f(snap_vsock)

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
        snapshot_path: File.join(snap_dir, "state.snap"),
        mem_backend: {
          backend_type: "File",
          backend_path: File.join(snap_dir, "memory.snap")
        },
        enable_diff_snapshots: false,
        resume_vm: true
      })

      puts "[FC:#{vm_id}] Restored from snapshot (group: #{@rootfs_group})"

      # snap_vsock is now bound by Firecracker — store for send_to_agent
      @vsock_path = snap_vsock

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
      # @vsock_path: set to snap_dir/vsock.sock after snapshot restore.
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
