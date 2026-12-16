# Benchmarks: Road against the CRuby frameworks

One scenario, six servers, one process each. The question is how much work each one
does per CPU-second, because that is what a small VPS sells.

## Scenario

- `GET /up` answers `{"status":"ok"}` as `application/json`.
- `GET /items/:id` reads one row of a 10,000-row SQLite table through a prepared
  statement and answers it as 87 bytes of JSON built with `JSON.generate`. A missing
  row answers 404.

Every app answers the same body bytes. The apps are in `probes/bench/`:

| Target | App | Server |
| --- | --- | --- |
| Rails 8.1.4.1 | `rails.ru`: one-file API app, production, logging off | Puma 8.1.3 |
| Sinatra 4.2.2 | `sinatra.ru`: `Sinatra::Base`, production, logging off | Puma 8.1.3 |
| Hanami | `hanami.ru`: hanami-router 3.0.1 + `Hanami::Action` (hanami-controller 2.3.3). A full Hanami app adds more middleware | Puma 8.1.3 |
| Roda 3.110.0 | `roda.ru`: no plugins | Puma 8.1.3 |
| Road on CRuby | `road.ru` → `road/app.rb` through `Road.call(env)` | Puma 8.1.3 |
| Road native | `road/server.rb`, the same `road/app.rb` compiled by Spinel `300660eb1` | `Road::Server`, 1 worker |

The CRuby apps share `items.rb` (the sqlite3 2.10.2 gem). Road uses `Road::SQLite`,
which wraps the same gem on CRuby and calls libsqlite3 through FFI natively. CRuby is
4.0.10 with YJIT. Puma runs in single mode with one thread (`-t 1:1 -w 0`), so every
target is one process on one core.

## Method

`probes/bench/run` starts each server, warms it up with 2 s of wrk, then runs wrk for
8 s (2 threads, 32 connections) and reads the server's CPU time from `ps` before and
after (`probes/bench/cpu_bench`). wrk runs on the same machine. Each target ran in two
passes; the table shows the better pass for each row. Apple M1 Max, macOS 15.8.1,
wrk 4.2.0, 2026-12-09.

```bash
SPINEL_ROOT=/path/to/spinel probes/bench/run            # all targets
SPINEL_ROOT=/path/to/spinel probes/bench/run roda road-native
```

## Results (Mac)

`GET /up`:

| Target | req/s | CPU (cores) | req per CPU-second | vs Rails | p99 | RSS |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Rails | 7,900 | 1.05 | 7,500 | 1.0× | 5.6 ms | 92 MB |
| Sinatra | 15,800 | 1.08 | 14,600 | 1.9× | 3.6 ms | 65 MB |
| Hanami | 22,500 | 1.05 | 21,400 | 2.9× | 2.3 ms | 59 MB |
| Roda | 31,300 | 1.05 | 29,900 | 4.0× | 2.1 ms | 54 MB |
| Road on CRuby | 32,200 | 1.07 | 30,100 | 4.0× | 1.8 ms | 54 MB |
| **Road native** | **138,000** | 0.99 | **138,700** | **18.5×** | 0.50 ms | 4 MB |

`GET /items/:id`:

| Target | req/s | CPU (cores) | req per CPU-second | vs Rails | p99 | RSS |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Rails | 7,300 | 1.05 | 7,000 | 1.0× | 6.0 ms | 94 MB |
| Sinatra | 13,800 | 1.08 | 12,900 | 1.8× | 3.8 ms | 65 MB |
| Hanami | 19,000 | 1.05 | 18,200 | 2.6× | 2.7 ms | 60 MB |
| Roda | 26,300 | 1.05 | 24,900 | 3.6× | 2.1 ms | 55 MB |
| Road on CRuby | 27,800 | 1.06 | 26,200 | 3.7× | 1.9 ms | 52 MB |
| **Road native** | **82,200** | 0.99 | **82,800** | **11.8×** | 0.77 ms | 5 MB |

What this says:

- On CRuby, Road is as fast as Roda, the fastest of the established frameworks, and
  about 2× Sinatra and 4× Rails per CPU-second.
- Compiled, the same source does 4.6× Roda on `/up` and 3.3× on `/items/:id`, at a
  tenth of the memory. On `/items/:id` SQLite and JSON are a larger share of the work,
  so the gap narrows.
- The wrk client shares the machine, so absolute req/s is capped by it; the
  per-CPU-second column is the comparable one.

## Results (VPS)

The same apps on a Vultr `vhp-1c-2gb-amd` (1 AMD vCPU, 2 GB, the "$12 server",
Warsaw, Debian 13), with wrk on a separate `vhp-4c-8gb-amd` in the same region. Ruby
4.0.10 with YJIT and Spinel `300660eb1` were built on the load generator and copied to
the box, so both runtimes match the Mac setup. Server CPU comes from `/proc` on the
box. 2026-12-09, two passes, the better pass per row.

`GET /items/:id` (CPU-bound on every target):

| Target | req/s | CPU (cores) | req per CPU-second | vs Rails | p99 | RSS |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Rails | 3,700 | 1.00 | 3,700 | 1.0× | 12.2 ms | 100 MB |
| Sinatra | 5,400 | 1.01 | 5,400 | 1.5× | 9.5 ms | 70 MB |
| Hanami | 7,500 | 1.00 | 7,500 | 2.0× | 8.5 ms | 73 MB |
| Roda | 10,600 | 1.00 | 10,600 | 2.9× | 5.7 ms | 103 MB |
| Road on CRuby | 11,800 | 1.01 | 11,700 | 3.2× | 5.1 ms | 105 MB |
| **Road native** | **39,400** | 1.01 | **39,100–39,800** | **10.7×** | 1.7 ms | 7 MB |

`GET /up`:

| Target | req/s | CPU (cores) | req per CPU-second | vs Rails | p99 | RSS |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Rails | 4,100 | 1.00 | 4,100 | 1.0× | 11.3 ms | 100 MB |
| Sinatra | 6,900 | 1.00 | 6,900 | 1.7× | 8.1 ms | 71 MB |
| Hanami | 9,900 | 1.00 | 9,900 | 2.4× | 6.0 ms | 71 MB |
| Roda | 14,600 | 1.00 | 14,600 | 3.6× | 4.4 ms | 113 MB |
| Road on CRuby | 14,900 | 1.00 | 15,000 | 3.7× | 4.1 ms | 116 MB |
| **Road native** | **65,700** | 0.70 | ~92,000 | ~23× | 0.65 ms | 5 MB |

Road native does not fill the core on `/up`. It stays at 61–67k req/s and 0.56–0.70
cores whether wrk runs 2 threads with 32 connections or 4 with 128, while the CPU-bound
`/items/:id` reaches 1.0 core. So the box's network path caps it, not Road or wrk, and
its per-CPU-second figure at part load is approximate. `/items/:id` is the clean
comparison: natively, Road does 3.7× Roda and 10.7× Rails on one vCPU.
