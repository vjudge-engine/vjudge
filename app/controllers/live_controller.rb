class LiveController < ApplicationController
  skip_before_action :authenticate_request, only: [:show]

  WORKER_KEY_PREFIX = 'vjudge:worker:'.freeze
  WINDOW = 5
  RECENT_LIMIT = 12
  QUEUE_PREVIEW = 15

  def show
    since = WINDOW.seconds.ago
    payload = {
      ts: Time.now.to_f,
      window_s: WINDOW,
      queue: safe { Resque.size('default') } || 0,
      queue_total: safe { Resque.queues.sum { |q| Resque.size(q) } } || 0,
      queue_preview: safe { queue_preview } || [],

      submitted_recent: safe { Submission.unscoped.where('created_at > ?', since).count } || 0,
      done_recent:      safe { Submission.unscoped.where('finished_at > ? AND status_id >= ?', since, 3).count } || 0,

      total_submissions: safe { Submission.unscoped.count } || 0,
      total_terminal:    safe { Submission.unscoped.where('status_id >= ?', 3).count } || 0,
      total_accepted:    safe { Submission.unscoped.where(status_id: 3).count } || 0,

      by_status: safe { Submission.unscoped.where('created_at > ?', since).group(:status_id).count } || {},
      recent_done: safe { recent_done } || [],

      active_jobs: safe { active_jobs } || [],

      workers: safe { read_workers } || [],
      resque:  safe { read_resque_state } || { total: 0, working: 0, idle: 0 },
      errors:  @errors
    }
    payload[:arrival_rate] = (payload[:submitted_recent].to_f / WINDOW).round(2)

    render json: payload
  end

  private

  def safe
    yield
  rescue => e
    (@errors ||= []) << "#{e.class}: #{e.message}"
    Rails.logger.warn("[LiveController] #{e.class}: #{e.message}")
    nil
  end

  def recent_done
    Submission.unscoped
              .where.not(finished_at: nil)
              .order(finished_at: :desc)
              .limit(RECENT_LIMIT)
              .pluck(:id, :token, :status_id, :language_id, :finished_at, :time)
              .map { |id, tok, sid, lid, fin, t|
                {
                  id: id,
                  token: tok,
                  status_id: sid,
                  language_id: lid,
                  finished_at: fin.to_f,
                  time: t&.to_f
                }
              }
  end

  def active_jobs
    Resque.workers.map do |w|
      job = w.job rescue nil
      next nil if job.nil? || job.empty?
      payload = job['payload'] || {}
      sub_id = extract_submission_id(payload['args'] || [])
      sub = sub_id ? (Submission.unscoped.where(id: sub_id).first rescue nil) : nil
      lang = sub&.language
      run_at = Time.parse(job['run_at']) rescue nil
      {
        worker:        w.to_s,
        host:          w.to_s.split(':').first,
        queue:         job['queue'],
        run_at:        run_at&.to_f,
        elapsed_s:     run_at ? (Time.now - run_at).round(2) : nil,
        submission_id: sub_id,
        status_id:     sub&.status_id,
        language_id:   lang&.id,
        language_name: lang&.name
      }
    end.compact
  end

  def queue_preview
    return [] unless Resque.queues.any?
    items = []
    Resque.queues.each do |q|
      Array(Resque.peek(q, 0, QUEUE_PREVIEW)).each do |job|
        sub_id = extract_submission_id(job['args'] || job[:args] || [])
        sub = sub_id ? (Submission.unscoped.where(id: sub_id).first rescue nil) : nil
        items << {
          queue: q,
          submission_id: sub_id,
          status_id: sub&.status_id,
          language_id: sub&.language_id,
          language_name: sub&.language&.name,
          waiting_s: sub ? (Time.now - sub.created_at).round(1) : nil
        }
        break if items.size >= QUEUE_PREVIEW
      end
      break if items.size >= QUEUE_PREVIEW
    end
    items
  end

  # Resque jobs enqueued via ActiveJob (SandboxJob) wrap the original args inside
  # an ActiveJob::QueueAdapters::ResqueAdapter::JobWrapper hash:
  #   args: [{ "job_class" => "SandboxJob", "arguments" => [123], ... }]
  # Plain Resque jobs pass a bare integer:  args: [123]
  # Globalid form: arguments: [{"_aj_globalid" => "gid://vjudge/Submission/123"}]
  def extract_submission_id(args)
    return nil if args.blank?
    first = args.first
    case first
    when Integer, String
      Integer(first) rescue nil
    when Hash
      inner = first['arguments'] || first[:arguments] || []
      val = inner.first
      case val
      when Integer, String then Integer(val) rescue nil
      when Hash
        gid = val['_aj_globalid'] || val[:_aj_globalid]
        gid && gid[%r{/(\d+)\z}, 1]&.to_i
      end
    end
  end

  def read_workers
    redis = Resque.redis
    keys = []
    redis.scan_each(match: "#{WORKER_KEY_PREFIX}*") { |k| keys << k }
    return [] if keys.empty?
    Array(redis.mget(*keys)).compact.map do |v|
      begin
        JSON.parse(v)
      rescue JSON::ParserError
        nil
      end
    end.compact
  end

  def read_resque_state
    workers = Resque.workers
    {
      total: workers.size,
      working: workers.count { |w| safe_state?(w, :working?) },
      idle: workers.count { |w| safe_state?(w, :idle?) }
    }
  end

  def safe_state?(worker, method)
    worker.public_send(method)
  rescue
    false
  end
end
