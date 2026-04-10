# frozen_string_literal: true

# =============================================================================
# SandboxRunner — Abstract base class for code execution sandboxes.
#
# This provides a unified interface so IsolateJob doesn't need to know whether
# it's running code inside `isolate`, a Firecracker MicroVM, or any future
# backend. Each backend implements these methods:
#
#   #initialize_sandbox   — prepare the execution environment
#   #stage_files          — write source code, stdin, additional files into sandbox
#   #compile              — run the compile command; return :success or :failure
#   #run                  — execute the user's program
#   #read_stdout          — read captured stdout from sandbox
#   #read_stderr          — read captured stderr from sandbox
#   #read_metadata        — return a hash of execution metadata (time, memory, etc.)
#   #cleanup              — tear down the sandbox
# =============================================================================
module SandboxRunner
  class Base
    attr_reader :submission

    def initialize(submission)
      @submission = submission
    end

    # Lifecycle: called in order by the job
    def initialize_sandbox
      raise NotImplementedError
    end

    def stage_files
      raise NotImplementedError
    end

    def compile
      raise NotImplementedError
    end

    def run
      raise NotImplementedError
    end

    def read_stdout
      raise NotImplementedError
    end

    def read_stderr
      raise NotImplementedError
    end

    def read_metadata
      raise NotImplementedError
    end

    def cleanup(raise_exception: true)
      raise NotImplementedError
    end

    protected

    # Parse isolate-style metadata file content into a symbolized hash.
    # Both Isolate and Firecracker guest agents produce this format:
    #   time:0.005
    #   time-wall:0.050
    #   max-rss:3048
    #   cg-mem:3048
    #   exitcode:0
    def parse_metadata(content)
      meta = {}
      content.to_s.each_line do |line|
        key, value = line.strip.split(":", 2)
        next unless key && value
        meta[key.to_sym] = value
      end
      meta
    end

    def determine_status(status_code, exit_signal)
      if status_code == "TO"
        Status.tle
      elsif status_code == "SG"
        Status.find_runtime_error_by_status_code(exit_signal)
      elsif status_code == "RE"
        Status.nzec
      elsif status_code == "XX"
        Status.boxerr
      elsif exit_signal.to_i != 0
        Status.find_runtime_error_by_status_code(exit_signal)
      else
        Status.ac
      end
    end
  end
end
