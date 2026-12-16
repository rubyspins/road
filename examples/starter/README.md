# Inventory starter

A tiny Road service: items in SQLite, `GET /items/:id` and `POST /items`, one migration,
one test that runs on CRuby and natively. `road new NAME` starts an app from it (or copy the
files `FILES` lists).

```sh
road spin-up                                # install gems if needed, migrate and start on CRuby
```

Or run each step explicitly:

```sh
bundle install
bin/check                                   # the test on CRuby (and natively with SPINEL_ROOT)
```

## Run on CRuby

```sh
bundle exec road db migrate                 # inventory: inventory.sqlite3 at schema version 1
bundle exec road server --port 4593         # CRuby dev server (reloads on edit)
curl -s -X POST -H 'content-type: application/json' -d '{"name":"Pen","quantity":3}' http://127.0.0.1:4593/items
curl -s http://127.0.0.1:4593/items/1
```

## Build and run natively

Build Spinel at the commit in `Road::SPINEL` (`bundle exec ruby -e 'require "road"; puts Road::SPINEL'`)
following its README, then:

```sh
SPINEL_ROOT=/path/to/spinel bundle exec road-build server.rb -o build/inventory
build/inventory migrate
PORT=4593 build/inventory                   # serves; BIND defaults to 127.0.0.1
```

`INVENTORY_DB` chooses the database file (default `inventory.sqlite3`), `PORT` and `BIND`
the address, `WORKERS` the number of worker processes (Road's docs/operations.md lists
the rest). `build/inventory help` lists the commands; `build/inventory doctor` checks the
setup.

Commit `Gemfile.lock` once `bundle install` has made it: it pins the exact gem
revisions your native build was verified with.

## API

| Request | Response |
|---|---|
| `POST /items {"name":"Pen","quantity":3}` | `201 {"id":1,"name":"Pen","quantity":3}` |
| `POST /items` with a blank name or a negative or non-integer quantity | `422 {"error":"invalid","fields":{...}}` |
| `GET /items/1` | `200 {"id":1,"name":"Pen","quantity":3}` |
| `GET /items/99`, any other path | `404 {"error":"not_found"}` |

`quantity` defaults to 0.
