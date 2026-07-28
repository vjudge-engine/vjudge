# frozen_string_literal: true

require "fileutils"

module SandboxRunner
  # =========================================================================
  # SnapshotCache — disk-backed snapshots with tmpfs hot cache and TTL eviction.
  #
  # One snapshot per language group. Each group directory contains:
  #   state.snap, memory.snap, rootfs.master.ext4
  #
  # At restore time, rootfs.master.ext4 is copied to a per-VM path and the
  # snapshot dir's rootfs.ext4 is temporarily symlinked to the copy during
  # the brief flock-protected restore window (~150ms). After Firecracker opens
  # the FD, the symlink is removed. This allows unlimited concurrent VMs per
  # group with only 1 snapshot on disk.
  #
  # Layout:
  #   DISK (permanent):  /opt/firecracker/snapshots/{group}/
  #   TMPFS (hot cache): /tmp/firecracker-snapshots/{group}/
  #
  # TTL eviction frees tmpfs (RAM) for idle groups. On next use, the group
  # is reloaded from disk automatically.
  #
  # Thread safety: uses file locks (flock) for cross-process safety.
  #   Resque workers are forked processes — in-memory locks don't work.
  # =========================================================================
  class SnapshotCache
    SNAPSHOT_FILES = %w[state.snap memory.snap rootfs.master.ext4].freeze

    attr_reader :disk_dir, :cache_dir, :ttl

    def initialize(
      disk_dir:  ENV.fetch("FIRECRACKER_SNAPSHOT_DISK_DIR", "/opt/firecracker/snapshots"),
      cache_dir: ENV.fetch("FIRECRACKER_SNAPSHOT_DIR", "/tmp/firecracker-snapshots"),
      ttl:       ENV.fetch("SNAPSHOT_CACHE_TTL", "300").to_i
    )
      @disk_dir  = disk_dir
      @cache_dir = cache_dir
      @ttl       = ttl
      @evictor   = nil

      FileUtils.mkdir_p(disk_dir)  rescue nil
      FileUtils.mkdir_p(cache_dir) rescue nil
    end

    # Is a snapshot available (on disk or in cache) for this group?
    def available?(group)
      cached?(group) || on_disk?(group)
    end

    # Is the snapshot currently in the tmpfs cache?
    def cached?(group)
      dir = File.join(cache_dir, group)
      SNAPSHOT_FILES.all? { |f| File.exist?(File.join(dir, f)) }
    end

    # Is the snapshot stored on disk?
    def on_disk?(group)
      dir = File.join(disk_dir, group)
      SNAPSHOT_FILES.all? { |f| File.exist?(File.join(dir, f)) }
    end

    # Ensure snapshot is in tmpfs. Loads from disk if needed.
    # Returns the cache path or nil.
    def ensure_cached(group)
      cache_path = File.join(cache_dir, group)

      return cache_path if cached?(group)   # fast path — no lock needed

      # Serialize the disk→tmpfs copy across processes. Without this, N workers
      # that all see !cached? after a TTL eviction will race to write the same
      # destination files concurrently, corrupting state.snap / memory.snap.
      # The lock file lives on the stable disk volume so it survives tmpfs eviction.
      load_lock = File.join(disk_dir, group, ".load.lock")
      FileUtils.mkdir_p(File.join(disk_dir, group))
      File.open(load_lock, File::RDWR | File::CREAT, 0644) do |f|
        f.flock(File::LOCK_EX)
        return cache_path if cached?(group)   # re-check: another process may have loaded it

        if on_disk?(group)
          if load_to_cache(group)
            start_evictor
            return cache_path
          end
        end
      end

      nil
    end

    # Record that a group's snapshot was just used (resets TTL timer).
    # Uses a timestamp file for cross-process visibility.
    def touch(group)
      dir = File.join(cache_dir, group)
      ts_file = File.join(dir, ".last_access")
      File.write(ts_file, Time.now.to_f.to_s) rescue nil
    end

    # Persist a snapshot from tmpfs to disk.
    def persist_to_disk(group)
      src_dir = File.join(cache_dir, group)
      dst_dir = File.join(disk_dir, group)

      return false unless cached?(group)

      FileUtils.mkdir_p(dst_dir)
      SNAPSHOT_FILES.each do |f|
        src = File.join(src_dir, f)
        dst = File.join(dst_dir, f)
        system("cp", "--reflink=auto", src, dst) if File.exist?(src)
      end

      touch(group)
      puts "[SnapshotCache] Persisted #{group} to disk → #{dst_dir}"
      true
    end

    # Evict a group from tmpfs cache (free RAM).
    def evict(group)
      dir = File.join(cache_dir, group)
      if Dir.exist?(dir)
        FileUtils.rm_rf(dir)
        puts "[SnapshotCache] Evicted #{group} from cache (RAM freed)"
      end
    end

    # Evict groups idle beyond TTL.
    def evict_stale
      now = Time.now
      Dir.glob(File.join(cache_dir, "*")).each do |dir|
        next unless File.directory?(dir)
        group = File.basename(dir)

        ts_file = File.join(dir, ".last_access")
        last = if File.exist?(ts_file)
                 Time.at(File.read(ts_file).to_f)
               else
                 File.mtime(dir)
               end

        if now - last >= ttl
          # Check no restore is in progress (flock would be held)
          lock_file = File.join(dir, ".restore.lock")
          if File.exist?(lock_file)
            f = File.open(lock_file, File::RDONLY)
            got_lock = f.flock(File::LOCK_EX | File::LOCK_NB)
            if got_lock
              f.flock(File::LOCK_UN)
              f.close
              # Lock was free → no active restore. Also check for live per-VM
              # vsock sockets — they live in snap_dir while VMs are running.
              # If any exist, a VM is still active in this group; skip eviction.
              active_vsocks = Dir.glob(File.join(dir, "vsock.vm-*.sock"))
              if active_vsocks.any?
                next
              end
              FileUtils.rm_rf(dir)
              puts "[SnapshotCache] TTL expired for #{group} — evicted (idle #{(now - last).to_i}s)"
            else
              f.close
              # Lock held → active restore → skip
            end
          else
            active_vsocks = Dir.glob(File.join(dir, "vsock.vm-*.sock"))
            next if active_vsocks.any?
            FileUtils.rm_rf(dir)
            puts "[SnapshotCache] TTL expired for #{group} — evicted (idle #{(now - last).to_i}s)"
          end
        end
      end
    end

    # Start the background evictor thread (idempotent, fork-safe).
    # Resque forks 20 worker processes; threads don't survive fork so @evictor
    # is always nil in children. Guard by PID so we don't double-spawn within
    # the same process and don't restart unnecessarily after fork.
    def start_evictor
      return if @evictor_pid == Process.pid && @evictor&.alive?

      @evictor_pid = Process.pid
      @evictor = Thread.new do
        loop do
          sleep [ttl / 2, 30].max
          evict_stale
        rescue => e
          puts "[SnapshotCache] Evictor error: #{e.message}"
        end
      end
      @evictor.name = "snapshot-cache-evictor"
    end

    private

    # Copy snapshot files from disk to tmpfs cache.
    def load_to_cache(group)
      src_dir = File.join(disk_dir, group)
      dst_dir = File.join(cache_dir, group)

      FileUtils.mkdir_p(dst_dir)
      SNAPSHOT_FILES.each do |f|
        src = File.join(src_dir, f)
        dst = File.join(dst_dir, f)
        unless system("cp", "--reflink=auto", src, dst)
          FileUtils.rm_rf(dst_dir)
          warn "[SnapshotCache] Failed to load #{group} into cache; falling back without tmpfs cache"
          return false
        end
      end

      touch(group)
      puts "[SnapshotCache] Loaded #{group} from disk to cache"
      true
    end
  end
end
