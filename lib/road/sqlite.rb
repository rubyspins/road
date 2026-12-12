# Road::SQLite is Spinoff's SQLite connection (the spin-off gem's spinoff/sqlite.rb),
# one API on both runtimes: FFI to libsqlite3 natively, the sqlite3 gem on CRuby.
#
#   db = Road::SQLite.new("app.sqlite3")
#   db.exec("PRAGMA journal_mode=WAL")           # statements without rows
#   st = db.prepare("SELECT id, title FROM posts WHERE id = ?")
#   st.reset
#   st.bind_int(1, 42)                           # bind_text(i, str) for text
#   while st.step                                # true while a row is ready
#     st.int(0); st.text(1)                      # typed column reads
#   end
#   db.last_insert_id; db.changes; st.close; db.close
#
# For rows of unknown shape: st.column_count, st.column_name(i) and st.column_type(i)
# (Road::SQLite::INTEGER, FLOAT, TEXT, BLOB or NULL), then st.int, st.float or st.text.
# Reset a statement once you have read what you need: one left on a row holds a WAL
# read snapshot. Spinoff's README covers the details. A failing call raises
# Road::SQLiteError (Spinoff::SQLiteError) with SQLite's message.
#
# Needs the spin-off gem, 0.8.2 or later (gem "spin-off", ">= 0.8.2", "< 0.9"; Road
# itself does not depend on it). Without it, CRuby raises a LoadError that says so.
# A native build finds it through spinel -I, which bin/road-build adds. For
# Sequel-style queries on the same connection, require "spinoff" and use
# Spinoff::Database.
if RUBY_ENGINE == "spinel"
  require "spinoff/sqlite" # road-build adds the bundle's spin-off to the search path
else
  begin
    require "spinoff/sqlite"
  rescue LoadError => e
    raise LoadError, "road/sqlite needs the spin-off gem (0.8.2 or later): add gem \"spin-off\" " \
                     "to the Gemfile and run bundle install (#{e.message})"
  end
end

class Road
  SQLite = Spinoff::SQLite
  SQLiteError = Spinoff::SQLiteError
end
