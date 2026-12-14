# CRuby only: a forked worker opens its own session connection and resolves the block
# path itself; the parent keeps its own. Run: ruby probes/rack/sqlite_sessions_fork.rb
require_relative "../../lib/road/server_sessions"
require_relative "../../lib/road/sqlite_sessions"

$path = "build/sessions_fork_parent.sqlite3"
NOW = 1_800_000_000
Dir.mkdir("build") unless Dir.exist?("build")
%w[parent child].each do |name|
  path = "build/sessions_fork_#{name}.sqlite3"
  [path, "#{path}-wal", "#{path}-shm"].each { |f| File.delete(f) if File.exist?(f) }
end

STORE = Road::SQLiteSessions.new { $path }
STORE.install
STORE.session_create("digest-p", "parent", "{}", NOW + 60, NOW)
STORE.close # close writable connections before forking, as SQLite asks
reader, writer = IO.pipe
pid = fork do
  reader.close
  $path = "build/sessions_fork_child.sqlite3"
  STORE.install # first use in this process: resolve the path and open our own connection
  STORE.session_create("digest-c", "child", "{}", NOW + 60, NOW)
  writer.puts "child: #{STORE.path}, #{STORE.count(NOW)} session"
  writer.close
  exit!(0)
end
writer.close
puts reader.read
Process.wait(pid)
puts "parent: #{STORE.path}, #{STORE.count(NOW)} session, child exit #{$?.exitstatus}"
