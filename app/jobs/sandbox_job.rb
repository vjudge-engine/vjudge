# frozen_string_literal: true

# =============================================================================
# SandboxJob â€” drop-in replacement for IsolateJob that delegates to a
# configurable SandboxRunner backend (Isolate or Firecracker).
#
# Set ENV["SANDBOX_BACKEND"] = "firecracker" to use MicroVMs.
# Default is "isolate" (preserves existing behavior).
#
# This file is meant to coexist with isolate_job.rb during migration.
# Once Firecracker is validated, IsolateJob can be removed and this
# can be renamed or IsolateJob can be updated to delegate here.
# =============================================================================
class SandboxJob < ApplicationJob
  retry_on RuntimeError, wait: 0.1.seconds, attempts: 100

  queue_as ENV["VJUDGE_VERSION"].to_sym

  def perform(submission_id)
    @submission = Submission.find(submission_id)
    @submission.update(status: Status.process, started_at: DateTime.now, execution_host: ENV["HOSTNAME"])

    time = []
    memory = []
    runner = nil

    @submission.number_of_runs.times do
      runner = build_runner(@submission)

      runner.initialize_sandbox
      # Reset the snapshot TTL at the start of execution so the evictor doesn't
      # expire the group's snapshot while this VM is still running (VMs can live
      # 30–60s; TTL is only touched again at cleanup otherwise).
      SandboxRunner::Firecracker::SNAPSHOT_CACHE.touch(runner.rootfs_group) if runner.respond_to?(:rootfs_group)
      runner.stage_files

      if runner.compile == :failure
        runner.cleanup(raise_exception: false)
        return
      end

      runner.run
      verify(runner)

      time << @submission.time
      memory << @submission.memory

      runner.cleanup
      break if @submission.status != Status.ac
    end

    @submission.time = time.inject(&:+).to_f / time.size
    @submission.memory = memory.inject(&:+).to_f / memory.size
    @submission.save

  rescue Exception => e
    raise e.message unless @submission
    @submission.update(message: e.message, status: Status.boxerr, finished_at: DateTime.now)
    runner&.cleanup(raise_exception: false)
  ensure
    call_callback
  end

  private

  def build_runner(submission)
    backend = ENV.fetch("SANDBOX_BACKEND", "isolate")
    case backend
    when "firecracker"
      SandboxRunner::Firecracker.new(submission)
    when "isolate"
      SandboxRunner::Isolate.new(submission)
    else
      raise "Unknown SANDBOX_BACKEND: #{backend}"
    end
  end

  def verify(runner)
    @submission.finished_at = DateTime.now

    metadata = runner.read_metadata

    @submission.time       = metadata[:time]
    @submission.wall_time  = metadata[:"time-wall"]
    @submission.memory     = metadata[:"cg-mem"] || metadata[:"max-rss"]
    @submission.stdout     = runner.read_stdout
    @submission.stderr     = runner.read_stderr
    @submission.exit_code  = metadata[:exitcode].try(:to_i) || 0
    @submission.exit_signal = metadata[:exitsig].try(:to_i)
    @submission.message    = metadata[:message]
    @submission.status     = determine_status(metadata[:status], @submission.exit_signal)

    if @submission.status == Status.boxerr &&
       (
         @submission.message.to_s.match(/^execve\(.+\): Exec format error$/) ||
         @submission.message.to_s.match(/^execve\(.+\): No such file or directory$/) ||
         @submission.message.to_s.match(/^execve\(.+\): Permission denied$/)
       )
       @submission.status = Status.exeerr
    end
  end

  def determine_status(status, exit_signal)
    if status == "TO"
      Status.tle
    elsif status == "SG"
      Status.find_runtime_error_by_status_code(exit_signal)
    elsif status == "RE"
      Status.nzec
    elsif status == "XX"
      Status.boxerr
    elsif @submission.expected_output.nil? || strip(@submission.expected_output) == strip(@submission.stdout)
      Status.ac
    else
      Status.wa
    end
  end

  def strip(text)
    return nil unless text
    text.split("\n").collect(&:rstrip).join("\n").rstrip
  rescue ArgumentError
    text
  end

  def call_callback
    return unless @submission&.callback_url.present?

    serialized_submission = ActiveModelSerializers::SerializableResource.new(
      @submission,
      {
        serializer: SubmissionSerializer,
        base64_encoded: true,
        fields: SubmissionSerializer.default_fields
      }
    ).to_json

    Config::CALLBACKS_MAX_TRIES.times do
      begin
        response = HTTParty.put(
          @submission.callback_url,
          body: serialized_submission,
          headers: { "Content-Type" => "application/json" },
          timeout: Config::CALLBACKS_TIMEOUT
        )
        break
      rescue Exception => e
        # Retry
      end
    end
  rescue Exception => e
    # Swallow callback errors
  end
end
