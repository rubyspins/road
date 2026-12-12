# A service entry that uses Road::CLI, compiled natively and run on CRuby by
# probes/cli/check.rb, which compares stdout, stderr and exit statuses.
require_relative "../../lib/road/cli"
require_relative "../../lib/road/schema_status"

SCHEMA_VERSION = 3

def db_path = ENV.fetch("CLI_PROBE_DB", "")

cli = Road::CLI.new("cli-probe", revision: "r42")

cli.command("serve", "Serve HTTP (a stub here)") do |args|
  $stdout.puts "serving with #{args.length} extra arguments"
  0
end
cli.default("serve")

cli.command("db status", "Compare the database schema with this build") do |args|
  if args.empty?
    Road::SchemaStatus.report(db_path, SCHEMA_VERSION)
  else
    $stderr.puts "cli-probe: db status takes no arguments"
    2
  end
end

# This app owns its migrations, so it registers db migrate. The migration is synthetic:
# it only records the version.
cli.command("db migrate", "Bring the schema to VERSION (default #{SCHEMA_VERSION})") do |args|
  target = args.empty? ? SCHEMA_VERSION : args[0].to_i
  db = Road::SQLite.new(db_path)
  db.exec(%(CREATE TABLE IF NOT EXISTS "schema_info" ("version" integer DEFAULT (0) NOT NULL)))
  db.exec("DELETE FROM schema_info")
  db.exec("INSERT INTO schema_info (version) VALUES (#{target})")
  db.close
  $stdout.puts "migrated to version #{target}"
  0
end

cli.task("greet", "Print a greeting: greet NAME") do |args|
  if args.length == 1
    $stdout.puts "hello #{args[0]}"
    0
  else
    $stderr.puts "cli-probe: greet needs exactly one NAME"
    2
  end
end

cli.task("fail", "Exit 1, as a failing task does") do |args|
  $stderr.puts "cli-probe: fail failed on purpose"
  1
end

cli.require_env("CLI_PROBE_DB")
cli.check("database") do
  path = db_path
  if path.empty?
    "no database configured"
  elsif !File.file?(path)
    "database file does not exist"
  else
    Road::SchemaStatus.read(path) == SCHEMA_VERSION ? "" : "schema is not at version #{SCHEMA_VERSION}"
  end
end

# Registration mistakes raise at boot, before any command runs.
if ARGV == ["registration"]
  probe = Road::CLI.new("dup")
  probe.task("same", "first") { |args| 0 }
  ["task", "command", "builtin", "default", "check"].each do |kind|
    begin
      case kind
      when "task" then probe.task("same", "again") { |args| 0 }
      when "command"
        probe.command("x y", "first") { |args| 0 }
        probe.command("x y", "again") { |args| 0 }
      when "builtin" then probe.command("help me", "shadow") { |args| 0 }
      when "default" then probe.default("absent")
      when "check"
        probe.check("c") { "" }
        probe.check("c") { "" }
      end
      $stdout.puts "#{kind}: accepted"
    rescue ArgumentError => e
      $stdout.puts "#{kind}: #{e.message}"
    end
  end
  exit 0
end

exit cli.run(ARGV)
