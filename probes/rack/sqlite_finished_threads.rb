# CRuby only: connections of finished threads are closed, so a server that starts and
# stops threads (Puma) does not run out of files. Run: ruby probes/rack/sqlite_finished_threads.rb
require_relative "../../lib/road/server_sessions"
require_relative "../../lib/road/sqlite"
require_relative "../../lib/road/sqlite_sessions"

NOW = 1_800_000_000
Dir.mkdir("build") unless Dir.exist?("build")
PATHS = %w[sessions pool].to_h { |name| [name, "build/finished_threads_#{name}.sqlite3"] }
PATHS.each_value { |path| Dir["#{path}*"].each { |f| File.delete(f) } }

STORE = Road::SQLiteSessions.new(PATHS["sessions"])
STORE.install
POOL = Road::SQLitePool.new(PATHS["pool"])
POOL.connection

def open_files = Dir.children("/dev/fd").size

before = open_files
20.times do
  Thread.new { [STORE.count(NOW), POOL.connection] }.join
end
puts "pool: at most #{POOL.size <= 2 ? 2 : POOL.size} connections"
puts "files left open by 20 threads: #{open_files - before < 10 ? "few" : open_files - before}"
STORE.close
POOL.close
