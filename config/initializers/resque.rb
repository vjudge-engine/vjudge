Resque.redis = Redis.new(
  host:     ENV["REDIS_HOST"],
  port:     ENV["REDIS_PORT"],
  password: ENV["REDIS_PASSWORD"],
  thread_safe: true
)

if ENV["RESQUE_NAMESPACE"].present?
  Resque.redis.namespace = ENV["RESQUE_NAMESPACE"].to_sym
end

# Spawn a heartbeat thread inside Resque workers (not the Rails server).
# Pushes host CPU/RAM, running VM count, and snapshot freshness into Redis
# so the /live endpoint can aggregate without opening a worker-side port.
Resque.before_first_fork do
  WorkerMetrics.start!

  # Pre-warm the snapshot tmpfs cache so the first request per group doesn't
  # pay the disk→tmpfs load tax (~2-5s). Runs in a background thread so worker
  # startup is not blocked.
  if defined?(SandboxRunner::Firecracker)
    Thread.new do
      %w[gcc beam scripting python node jvm all].each do |g|
        begin
          SandboxRunner::Firecracker::SNAPSHOT_CACHE.ensure_cached(g)
        rescue => e
          Rails.logger.warn("[snapshot pre-warm] #{g}: #{e.class}: #{e.message}") if defined?(Rails)
        end
      end
    end
  end
end
