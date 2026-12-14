# How road-build runs the compiler: within a time budget, writing beside the output and
# swapping it in only on success. CRuby only (bin/road-build), never required by an app.
#
#   Road::Build.compile([spinel, ..., "-o", tmp], tmp, out, 180)  # => Road::Build::Result
#
# The compiler runs in its own process group. When the budget runs out, when it fails, or
# when road-build itself is interrupted (Ctrl-C, SIGTERM), the whole group is killed and
# reaped, the partial file is removed and the previous output is left as it was.
class Road
  module Build
    # Seconds a native app build may take by default. A first build of a mid-sized app
    # took 30 to 60 s on two vCPUs (Workshop Desk exceeded the old 30 s budget there);
    # bin/probe keeps its own 30 s per probe, and the server's limits are separate.
    DEFAULT_TIMEOUT = 180

    Result = Struct.new(:outcome, :seconds, :exit_status) do
      def ok? = outcome == :ok
    end

    # A budget from the command line: a whole number of seconds, at least 1.
    def self.timeout_value(text)
      raise ArgumentError, "--timeout needs a whole number of seconds, at least 1 (got #{text.inspect})" unless text.to_s.match?(/\A[1-9]\d{0,6}\z/)
      text.to_i
    end

    def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    # Runs command, which writes tmp; renames tmp to out when it exits 0 in time.
    # :ok, :timeout or :failed (with the exit status); out changes only on :ok.
    def self.compile(command, tmp, out, timeout)
      start = now
      File.delete(tmp) if File.exist?(tmp)
      pid = Process.spawn(*command, pgroup: true)
      status = nil
      begin
        deadline = start + timeout
        while status.nil? && now < deadline
          _, status = Process.wait2(pid, Process::WNOHANG)
          sleep 0.05 unless status
        end
        seconds = (now - start).round(1)
        return Result.new(:timeout, seconds, nil) if status.nil?
        return Result.new(:failed, seconds, status.exitstatus) unless status.success? && File.file?(tmp)
        File.rename(tmp, out) # an atomic swap, so a running service never sees half a binary
        installed = true
        Result.new(:ok, seconds, 0)
      ensure
        # A failed compiler can leave a child running even after we reaped its leader.
        stop_group(pid) unless status&.success?
        File.delete(tmp) if !installed && File.file?(tmp)
      end
    end

    # Kills the compiler's process group (the C compiler and anything else it started)
    # and reaps the compiler.
    def self.stop_group(pid)
      Process.kill("KILL", -pid)
    rescue Errno::ESRCH, Errno::EPERM
      nil
    ensure
      begin
        Process.wait(pid)
      rescue Errno::ECHILD
        nil
      end
    end
  end
end
