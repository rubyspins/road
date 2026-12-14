# Road::SQLiteSessions with a block: the database path is resolved when a process first
# opens its connection (install included), not when the app is loaded, so a test or a
# config file can still change it. The default path must never be created.
require_relative "../../lib/road/server_sessions"
require_relative "../../lib/road/sqlite_sessions"

module Config
  @path = "build/sessions_path_default.sqlite3"
  def self.path = @path

  def self.path=(path)
    @path = path
  end
end

def files(name)
  path = "build/sessions_path_#{name}.sqlite3"
  [path, "#{path}-wal", "#{path}-shm"]
end

Dir.mkdir("build") unless Dir.exist?("build")
%w[default a b].each { |name| files(name).each { |f| File.delete(f) if File.exist?(f) } }
NOW = 1_800_000_000

# Built while Config.path is still the default, as an app's class body would.
LAZY = Road::SQLiteSessions.new { Config.path }

class LazySite < Road
  STORE = server_sessions LAZY, max_age: 3600
end

Config.path = "build/sessions_path_a.sqlite3"
LAZY.install
LAZY.session_create("digest-1", "ada", "{}", NOW + 60, NOW)
puts "after the override: #{LAZY.path}, #{LAZY.count(NOW)} session"

# A second test database: change the path and close; the next use opens the new one.
Config.path = "build/sessions_path_b.sqlite3"
puts "still open on: #{LAZY.path}"
LAZY.close
LAZY.install
puts "after close: #{LAZY.path}, #{LAZY.count(NOW)} sessions"

# A restart: a new store on the first path finds its session.
Config.path = "build/sessions_path_a.sqlite3"
AGAIN = Road::SQLiteSessions.new { Config.path }
puts "restart: #{AGAIN.path}, #{AGAIN.count(NOW)} session"
AGAIN.close
LAZY.close

files("default").each { |f| puts "#{f} exists: #{File.exist?(f)}" }

begin
  Road::SQLiteSessions.new
rescue ArgumentError => e
  puts "no path: #{e.message}"
end
begin
  Road::SQLiteSessions.new("x.sqlite3") { "y.sqlite3" }
rescue ArgumentError => e
  puts "both: #{e.message}"
end
begin
  Road::SQLiteSessions.new { "" }.install
rescue ArgumentError => e
  puts "empty: #{e.message}"
end
