# Starts probes/worker.rb, lets it work and fail once, stops it with SIGTERM and prints
# what it saw: stdout, the stderr line, the exit status and whether it stopped quickly.
require "open3"
require "timeout"

stdin, out, err, wait = Open3.popen3(*ARGV)
stdin.close
lines = []
Timeout.timeout(10) do
  lines << out.gets while lines.size < 4 # started + three sends
end
error = Timeout.timeout(10) { err.gets }
sleep 0.3 # a few idle passes
started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
Process.kill("TERM", wait.pid)
status = wait.value
took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
lines.concat(out.read.lines)
puts lines
puts "stderr: #{error}"
puts "exit #{status.exitstatus}"
puts took < 0.5 ? "stopped within 0.5 s" : "took #{took.round(2)} s to stop"
