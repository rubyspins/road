# Native entry: Spinel compiles this file into the board executable, which both
# migrates and serves (docs/deploy-many-apps.md). Its command line is Road::CLI.
#
#   bin/road-build examples/board/bin/server.rb -o build/board/server
#   BOARD_DB=build/board/board.sqlite3 build/board/server migrate
#   BOARD_DB=build/board/board.sqlite3 PORT=8080 WORKERS=1 build/board/server
#   build/board/server help | version | doctor | db status | task list
#
# The same file runs on CRuby: ruby examples/board/bin/server.rb [COMMAND]
require_relative "../app"
require_relative "../../../lib/road/server"
require_relative "../../../lib/road/cli"
require_relative "../../../lib/road/schema_status"

def board_db = ENV.fetch("BOARD_DB", "board.sqlite3")

# Creates the schema and seeds an empty database, then exits.
def board_migrate(args)
  unless args.empty?
    $stderr.puts "board: migrate takes no arguments"
    return 2
  end
  Board::POSTS.configure(board_db)
  Board::POSTS.setup(ENV.fetch("BOARD_SEED", "10000").to_i)
  puts "board: migrated #{board_db}"
  0
end

cli = Road::CLI.new("board", revision: ENV.fetch("BOARD_REVISION", "dev"))

cli.command("serve", "Serve HTTP until SIGTERM") do |args|
  Board::POSTS.configure(board_db)
  Road::Server.from_env(Board.handler).run
  0
end
cli.default("serve")

# The board owns its schema, so it registers the write commands; migrate stays the
# name the systemd unit uses.
cli.command("migrate", "Create the schema and seed an empty database") { |args| board_migrate(args) }
cli.command("db migrate", "Same as migrate") { |args| board_migrate(args) }
cli.command("db status", "Compare the database schema with this build (read-only)") do |args|
  Road::SchemaStatus.report(board_db, Posts::SCHEMA_VERSION)
end

cli.task("count", "Print the number of posts") do |args|
  if Road::SchemaStatus.read(board_db) < 0
    $stderr.puts "board: no database; run migrate first"
    1
  else
    Board::POSTS.configure(board_db)
    puts Board::POSTS.count
    Board::POSTS.close
    0
  end
end

cli.routes(Board.router)

cli.require_env("BOARD_DB")
cli.check("database") do
  version = Road::SchemaStatus.read(board_db)
  if version < 0
    "database file does not exist"
  elsif version != Posts::SCHEMA_VERSION
    "schema is at version #{version}, this build expects #{Posts::SCHEMA_VERSION}"
  else
    ""
  end
end

exit cli.run(ARGV)
