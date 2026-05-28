require 'socket'
require 'json'

class WorkerMetrics
  GROUPS = %w[gcc beam scripting python node jvm all].freeze
  SNAPSHOT_DIR = '/tmp/firecracker-snapshots'.freeze
  VMS_DIR = '/tmp/firecracker-vms'.freeze
  TTL = 5
  INTERVAL = 1

  class << self
    def start!
      return if @started
      @started = true
      @prev_cpu = read_cpu_sample
      Thread.new { loop_forever }
    end

    private

    def loop_forever
      loop do
        begin
          publish(collect)
        rescue => e
          Rails.logger.warn("[WorkerMetrics] #{e.class}: #{e.message}") if defined?(Rails)
        end
        sleep INTERVAL
      end
    end

    def publish(payload)
      key = "vjudge:worker:#{payload[:host]}"
      Resque.redis.set(key, payload.to_json, ex: TTL)
    end

    def collect
      by_group, diag, detail = vms_by_group_with_diag
      {
        host: Socket.gethostname,
        ts: Time.now.to_f,
        vms: by_group.values.sum,
        vms_by_group: by_group,
        vms_detail: detail,
        vms_diag: diag,
        snaps: snapshot_ages,
        snap_last_restore: snapshot_last_restore,
        cpu: cpu_usage,
        ram: mem_usage,
        backend: ENV['SANDBOX_BACKEND'] || 'firecracker'
      }
    end

    def snapshot_last_restore
      GROUPS.each_with_object({}) do |g, h|
        path = File.join(SNAPSHOT_DIR, g, '.restore.lock')
        h[g] = File.exist?(path) ? (Time.now - File.mtime(path)).round(2) : nil
      end
    end

    def vms_by_group_with_diag
      counts = GROUPS.each_with_object({}) { |g, h| h[g] = 0 }
      counts['unknown'] = 0
      diag = { from_marker: 0, from_proc: 0, unknown_dirs: [] }
      detail = []
      now = Time.now
      Dir.glob(File.join(VMS_DIR, 'vm-*')).each do |dir|
        grp = read_marker(dir)
        if grp
          diag[:from_marker] += 1
        else
          grp = infer_group_from_proc(dir)
          if grp
            diag[:from_proc] += 1
            File.write(File.join(dir, 'group'), grp) rescue nil
          else
            diag[:unknown_dirs] << File.basename(dir) if diag[:unknown_dirs].size < 5
            grp = 'unknown'
          end
        end
        counts[grp] = (counts[grp] || 0) + 1

        age = (File.mtime(dir).then { |t| (now - t).round(2) }) rescue nil
        detail << { name: File.basename(dir), group: grp, age_s: age }
      end
      detail.sort_by! { |d| d[:age_s] || 0 }
      [counts, diag, detail.first(30)]
    end

    def read_marker(dir)
      marker = File.join(dir, 'group')
      return nil unless File.exist?(marker)
      v = File.read(marker).strip
      v.empty? ? nil : v
    rescue
      nil
    end

    # Fallback for VMs that pre-date the marker. Find the firecracker process by
    # matching --api-sock against the vm dir's socket path, then look at:
    #   1) /proc/<pid>/maps      — memory.snap is mmap'd MAP_PRIVATE for snapshot-restored VMs
    #   2) /proc/<pid>/fd/*      — open file descriptors (vsock socket, rootfs symlink target)
    # Result is cached per directory and persisted as a marker once found.
    def infer_group_from_proc(dir)
      @infer_cache ||= {}
      return @infer_cache[dir] if @infer_cache.key?(dir)

      sock_path = File.join(dir, 'firecracker.sock')
      return (@infer_cache[dir] = nil) unless File.exist?(sock_path)

      Dir.glob('/proc/[0-9]*/cmdline').each do |cmdfile|
        raw = File.read(cmdfile) rescue next
        next unless raw.include?(sock_path)
        pid = cmdfile.split('/')[2]

        grp = scan_for_group("/proc/#{pid}/maps")
        return (@infer_cache[dir] = grp) if grp

        Dir.glob("/proc/#{pid}/fd/*").each do |fd|
          target = File.readlink(fd) rescue nil
          next unless target
          GROUPS.each do |g|
            if target.include?("firecracker-snapshots/#{g}/") || target.include?("/snapshots/#{g}/")
              return (@infer_cache[dir] = g)
            end
          end
        end

        break
      end
      @infer_cache[dir] = nil
    rescue
      nil
    end

    def scan_for_group(path)
      content = File.read(path) rescue ''
      GROUPS.each do |g|
        return g if content.include?("firecracker-snapshots/#{g}/") ||
                    content.include?("/snapshots/#{g}/")
      end
      nil
    end

    def snapshot_ages
      GROUPS.each_with_object({}) do |g, h|
        path = File.join(SNAPSHOT_DIR, g, 'state.snap')
        h[g] = File.exist?(path) ? (Time.now - File.mtime(path)).to_i : nil
      end
    end

    # CPU: delta between samples of /proc/stat aggregate line
    def cpu_usage
      curr = read_cpu_sample
      return { percent: 0.0, cores: detect_cores } unless curr && @prev_cpu
      delta = curr.zip(@prev_cpu).map { |a, b| a - b }
      total = delta.sum
      idle = delta[3] # idle field
      pct = total.zero? ? 0.0 : ((1.0 - idle.to_f / total) * 100).round(1)
      @prev_cpu = curr
      { percent: pct, cores: detect_cores }
    end

    def read_cpu_sample
      line = File.foreach('/proc/stat').first
      return nil unless line && line.start_with?('cpu ')
      line.split[1, 7].map(&:to_i)
    rescue
      nil
    end

    def detect_cores
      File.readlines('/proc/cpuinfo').count { |l| l.start_with?('processor') }
    rescue
      0
    end

    def mem_usage
      info = {}
      File.foreach('/proc/meminfo') do |line|
        k, v = line.split(':')
        info[k] = v.to_s.strip.split.first.to_i # kB
      end
      total = info['MemTotal'].to_i
      avail = (info['MemAvailable'] || info['MemFree']).to_i
      used = total - avail
      pct = total.zero? ? 0.0 : (used.to_f / total * 100).round(1)
      { total_kb: total, used_kb: used, percent: pct }
    rescue
      { total_kb: 0, used_kb: 0, percent: 0.0 }
    end
  end
end
