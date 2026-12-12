require_relative "../../../lib/road/sqlite"
require "json"
require_relative "../records/post"

# Queries for posts. One SQLite connection per process: Road::Server forks its workers
# after boot, so the connection opens lazily on the first query in each process.
class Posts
  SCHEMA = <<~SQL
    CREATE TABLE IF NOT EXISTS posts (
      id INTEGER PRIMARY KEY,
      title TEXT NOT NULL,
      body TEXT NOT NULL,
      created_at INTEGER NOT NULL
    )
  SQL

  def initialize
    @path = ""
    @fixed_now = 0
    @db = nil
    @pid = 0
    @find = nil
    @latest = nil
    @insert = nil
    @count = nil
  end

  # fixed_now > 0 pins created_at (the probe needs stable output).
  def configure(path, fixed_now = 0)
    @path = path
    @fixed_now = fixed_now
    self
  end

  # The schema version setup records in schema_info (where Sequel and Spinoff keep it),
  # so `server db status` can compare a database with this build.
  SCHEMA_VERSION = 1

  # Creates the table and seeds count posts into an empty database, then closes the
  # connection so forked workers start without one. Run once at boot, before forking.
  def setup(count)
    db = connection
    db.exec(%(CREATE TABLE IF NOT EXISTS "schema_info" ("version" integer DEFAULT (0) NOT NULL)))
    db.exec("INSERT INTO schema_info (version) SELECT 0 WHERE NOT EXISTS (SELECT 1 FROM schema_info)")
    db.exec("UPDATE schema_info SET version = #{SCHEMA_VERSION} WHERE version < #{SCHEMA_VERSION}")
    if self.count == 0 && count > 0
      insert = db.prepare("INSERT INTO posts (title, body, created_at) VALUES (?, ?, ?)")
      db.exec("BEGIN")
      i = 1
      while i <= count
        insert.reset.bind_text(1, "Post #{i}").bind_text(2, "Seeded body #{i}. " * 4).bind_int(3, 1_700_000_000 + i)
        insert.step
        i += 1
      end
      db.exec("COMMIT")
      insert.close
    end
    close
  end

  def latest(limit)
    connection
    st = @latest.reset.bind_int(1, limit)
    list = []
    list << row(st) while st.step
    list
  end

  def find(id)
    connection
    st = @find.reset.bind_int(1, id)
    post = st.step ? row(st) : nil
    st.reset # release the read snapshot (see lib/road/sqlite.rb)
    post
  end

  def create(title, body)
    db = connection
    @insert.reset.bind_text(1, title).bind_text(2, body).bind_int(3, @fixed_now > 0 ? @fixed_now : Time.now.to_i)
    @insert.step
    db.last_insert_id
  end

  def count
    connection
    st = @count.reset
    n = st.step ? st.int(0) : 0
    st.reset
    n
  end

  def close
    return if @db.nil?
    @find&.close
    @latest&.close
    @insert&.close
    @count&.close
    @db.close
    @db = nil
    @find = nil
    @latest = nil
    @insert = nil
    @count = nil
  end

  private

  def connection
    db = @db
    return db if db && @pid == Process.pid
    db = Road::SQLite.new(@path)
    db.exec("PRAGMA journal_mode=WAL")
    db.exec("PRAGMA synchronous=NORMAL")
    db.exec("PRAGMA busy_timeout=2000")
    db.exec(SCHEMA)
    @find = db.prepare("SELECT id, title, body, created_at FROM posts WHERE id = ?")
    @latest = db.prepare("SELECT id, title, body, created_at FROM posts ORDER BY id DESC LIMIT ?")
    @insert = db.prepare("INSERT INTO posts (title, body, created_at) VALUES (?, ?, ?)")
    @count = db.prepare("SELECT count(*) FROM posts")
    @db = db
    @pid = Process.pid
    db
  end

  def row(st)
    Post.new(st.int(0), st.text(1), st.text(2), st.int(3))
  end
end
