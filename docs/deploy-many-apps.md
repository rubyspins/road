# Deploying many small Road apps

Go-style deployment for Road: each small app compiles to its own native executable,
runs as its own service on its own port, and keeps its own SQLite file. It replaces one
shared Ruby process that serves several apps on several ports. In the games backend
that process is `ruby-host` (`backend/host/port_router.rb`), which runs Puma with
games, nihongo, jibiki, ballet and mise in it.

## One app, one binary

```
apps/ballet/
  app.rb            # class Ballet < Road ... end
  bin/server.rb     # the entry: migrate or serve
```

The entry file is the app's whole program. `ARGV[0]` picks the command:

```ruby
require_relative "../app"
require_relative "../db/migrations" # MIGRATIONS: the app's migration objects, in order
require_relative "../../../lib/road/server"

case ARGV.empty? ? "serve" : ARGV[0]
when "migrate"
  db = Spinoff::SQLite.new(ENV.fetch("DATABASE_PATH"))
  Spinoff::Migrator.run(db, MIGRATIONS) # applies the pending ones, then exit
when "serve" then Road::Server.from_env(Ballet.handler).run
else
  $stderr.puts "usage: server [migrate|serve]"
  exit 2
end
```

`migrate` brings the database up to date and exits 0. `serve` (the default) serves
until SIGTERM. One binary does both, so a server never holds an app's source, a Ruby or
a gem. `examples/board/bin/server.rb` is the worked example. Its `migrate` runs the
board's own `CREATE TABLE IF NOT EXISTS` and seed for now. `Spinoff::Migrator.run(db,
migrations)` is being built in Spinoff (branch `feat/sequel-parity`). It keeps Sequel's
`schema_info` table, so a database Sequel migrated carries on where it stopped. The
example above is written against that API and works with spin-off 0.2 (the gem's
`require "spinoff"`).

For more than `migrate` and `serve`, the entry can use `road/cli` instead of a `case`.
It adds `help`, `version`, `doctor`, `task NAME` and the app's own commands. The board's
entry uses it, with `db status` reading `schema_info` without writing; see
[road-api.md](road-api.md#a-command-line-for-the-binary). An app whose migrations CRuby
runs (Games) registers no `db migrate` in the binary and keeps only `db status`.

Build it with the pinned Spinel:

    SPINEL_ROOT=~/projects/spinel bin/road-build examples/board/bin/server.rb -o build/board/server

`bin/road-build` refuses a Spinel checkout or `bin/spinel` that is not at the revision
`bin/probe` pins. It compiles with `--strict-require` inside the same 30-second budget
as the probes (`--timeout` raises it, e.g. on a 1-vCPU build host). It then swaps the
new executable into place with a rename, so a running service never sees half of one.
Build on the target OS and CPU, or on a machine that matches it. `bin/board-deploy`
builds on the host itself.

## One app, one unit, one port, one database

Deploy is: copy the binary, run `app migrate`, restart the unit. With systemd, migrate
is an `ExecStartPre`, so every restart migrates first and a failed migration keeps the
old process out of service instead of serving a half-migrated schema
(`examples/board/deploy/road-board.service`):

```ini
[Service]
ExecStartPre=/opt/road/bin/board-server migrate
ExecStart=/opt/road/bin/board-server serve
Environment=PORT=18080
Environment=WORKERS=1
Environment=SHUTDOWN_TIMEOUT=5
KillMode=mixed
Environment=BOARD_DB=/var/lib/road-board/board.sqlite3
DynamicUser=yes
StateDirectory=road-board
MemoryMax=256M
```

`systemctl stop` and `restart` send SIGTERM, which lets requests under way finish within
`SHUTDOWN_TIMEOUT` ([operations.md](operations.md)). `KillMode=mixed` sends it to the main
process only, which passes it on to its workers.

A podman quadlet works the same way: a scratch-like image holding the one binary,
`Exec=serve`, and the migrate step as a oneshot unit that the service `Requires=`.

Per app:

- **Port**: one per app, fixed in the unit. The edge proxy (nginx) maps each host name to
  it, just as it maps them to `ruby-host`'s ports today.
- **Database**: one SQLite file in the unit's `StateDirectory`. Only that app opens it.
- **Workers**: `WORKERS=1` by default. One native worker is a single-threaded event loop
  that serves thousands of requests a second (docs/server-poc.md). Raise it only for an
  app whose CPU use shows it needs more.
- **Logs**: `log_requests` prints one `GET /path 200 0.215ms` line per request to stdout,
  which journald (or podman) keeps per unit.
- **Uploads**: the server refuses bodies over `MAX_BODY` (64 KiB), so raise it per app
  (`Environment=MAX_BODY=10485760` for 10 MB photos, matching nginx's
  `client_max_body_size`). Bodies over `SPOOL_AT` (1 MiB) go to owner-only temp files in
  `TMPDIR` (systemd: `PrivateTmp=yes`), and `send_file` streams from disk, so a 1 GB
  upload and download peaks at 42 MB natively (`bin/membench`).
- **Headers and CORS**: `default_headers` and `cors` in the app class replace Roda's
  `default_headers` plugin and rack-cors.

## Memory

Measured on 2026-12-09 on macOS arm64 (Apple clang 17, Spinel `b0c011c47`), RSS from
`ps`:

| Process | RSS |
| --- | --- |
| Board native binary, `WORKERS=1`, after `migrate` and two requests | 3.5 MB |
| The same process after 2,000 more requests | 5.1 MB |
| Board on CRuby + Iodine (docs/server-poc.md) | about 74 MB |
| `ruby-host` Puma, threads only, all apps in one process | about 55 MB (the figure recorded in `backend/deploy/ruby-host.container`) |

Five native apps at about 5 MB each come to about 25 MB, against one 55 MB Puma for all
of them, and each app restarts, deploys and fails on its own. The `ruby-host` figure is
the one recorded with that unit, not a fresh measurement. Before cutting the first app
over, re-measure it on the box with
`podman stats --no-stream ruby-host`, and the native app with `ps -o rss` on Linux, where
RSS counts pages differently than on macOS.

## What is still missing for the backend apps

- Spinoff migrations (S3), so `migrate` can replay the apps' Sequel migrations.
- Native HMAC-SHA256 and RSA verify for JWT, and an HTTPS client: ballet's sign-in needs
  them before it can cut over.
