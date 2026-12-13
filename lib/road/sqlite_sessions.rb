# A SQLite backend for Road's server-side sessions (road/server_sessions), on Spinoff's
# connection: one table, road_sessions, in a file of the app's choosing (its main
# database or one of its own).
#
#   SESSIONS = Road::SQLiteSessions.new("db/sessions.sqlite3")
#   SESSIONS.install                  # CREATE TABLE IF NOT EXISTS; run it at deploy/migrate
#   class App < Road
#     server_sessions SESSIONS
#   end
#
# Each process opens its own connection on first use (WAL, synchronous NORMAL,
# busy_timeout), and again after a fork, so workers never share one. Per request that
# touches the session it costs one indexed SELECT; a request that changes it, one UPDATE
# (or INSERT for a new session); an unchanged session writes nothing. operations counts
# the statements this process ran.
#
# Needs the spin-off gem (0.8.3 or later), as road/sqlite does. A failing statement
# raises Spinoff::SQLiteError (DatabaseBusy past the busy timeout), which the request
# answers with a 500.
require "spinoff"
require_relative "server_sessions"

class Road
  class SQLiteSessions
    SCHEMA = <<~SQL
      CREATE TABLE IF NOT EXISTS road_sessions (
        id_digest TEXT PRIMARY KEY,
        account TEXT NOT NULL,
        data TEXT NOT NULL,
        expires_at INTEGER NOT NULL,
        created_at INTEGER NOT NULL
      ) WITHOUT ROWID;
      CREATE INDEX IF NOT EXISTS road_sessions_account ON road_sessions (account) WHERE account <> '';
      CREATE INDEX IF NOT EXISTS road_sessions_expires_at ON road_sessions (expires_at);
    SQL

    attr_reader :path, :operations

    def initialize(path, busy_timeout: 2000)
      raise ArgumentError, "busy_timeout must be a non-negative Integer" unless busy_timeout.is_a?(Integer) && busy_timeout >= 0
      @path = path
      @busy_timeout = busy_timeout
      @db = nil
      @pid = 0
      @operations = 0
    end

    def install
      db.run(SCHEMA)
      nil
    end

    def session_read(digest, now)
      found = nil
      @operations += 1
      db.each_values("SELECT account, data FROM road_sessions WHERE id_digest = ? AND expires_at > ?", [digest, now]) do |row|
        found = SessionRecord.new(row[0].to_s, row[1].to_s)
      end
      found
    end

    def session_create(digest, account, data, expires_at, now)
      @operations += 1
      db.write("INSERT INTO road_sessions (id_digest, account, data, expires_at, created_at) VALUES (?, ?, ?, ?, ?)",
               [digest, account, data, expires_at, now])
      nil
    end

    def session_update(digest, data, now)
      @operations += 1
      db.write("UPDATE road_sessions SET data = ? WHERE id_digest = ? AND expires_at > ?", [data, digest, now]) == 1
    end

    def session_delete(digest)
      @operations += 1
      db.write("DELETE FROM road_sessions WHERE id_digest = ?", [digest])
      nil
    end

    def session_revoke(account)
      return 0 if account.empty?
      @operations += 1
      db.write("DELETE FROM road_sessions WHERE account = ?", [account])
    end

    def session_expire(now, limit)
      @operations += 1
      db.write("DELETE FROM road_sessions WHERE id_digest IN " \
               "(SELECT id_digest FROM road_sessions WHERE expires_at <= ? LIMIT ?)", [now, limit])
    end

    # Live sessions (not yet expired) of account, or of everyone when account is nil.
    def count(now, account = nil)
      @operations += 1
      if account
        db.single_value("SELECT count(*) FROM road_sessions WHERE account = ? AND expires_at > ?", [account, now]).to_i
      else
        db.single_value("SELECT count(*) FROM road_sessions WHERE expires_at > ?", [now]).to_i
      end
    end

    def close
      current = @db
      current&.close
      @db = nil
    end

    private

    def db
      current = @db
      return current if current && @pid == Process.pid
      @pid = Process.pid
      @db = Spinoff.sqlite(@path, journal_mode: "wal", synchronous: "normal", busy_timeout: @busy_timeout)
    end
  end
end
