# Developing Spin Road

How the repository is laid out, what it needs, how every change is verified on both
runtimes, and how releases are cut. [AGENTS.md](AGENTS.md) has the short version for agents.

## What runs today

| Path | What it is |
| --- | --- |
| `lib/road.rb` | Road core: segment-tree router, typed `Request`/`Response`, form/HTML/JSON helpers, `Road.serve` for the native path and `Road.call(env)` for Rack on CRuby |
| `lib/road/server.rb` | `Road::Server`: plain-Ruby HTTP/1.1 event loop that Spinel compiles with no refusals into its single-threaded runtime, scaled by forked workers. Enforces header and body limits and an idle timeout, and exits cleanly on SIGTERM |
| `lib/road/transport.rb` | Socket transport for the server: epoll/kqueue and raw descriptors through FFI on native builds, `IO.select` and `TCPSocket` on CRuby |
| `lib/road/cors.rb`, `lib/road/session.rb`, `lib/road/template.rb` | Opt-in parts: CORS, signed cookie sessions with CSRF, precompiled ERB views |
| `lib/road/version.rb`, `CHANGELOG.md` | `Road::VERSION` (semver), `Road::SPINEL` (the verified compiler) and the release notes |
| `bin/road-build`, `bin/release`, `bin/membench` | One app to one native executable; cutting and tagging releases; peak RSS of big transfers |
| `lib/road/sqlite.rb` | `Road::SQLite`: the [spin-off](https://github.com/rubyspins/spinoff) gem's SQLite connection, FFI to libsqlite3 natively and the sqlite3 gem on CRuby |
| `examples/board/` | The server PoC app ([docs/server-poc.md](docs/server-poc.md)): Road + SQLite, one source for CRuby and the native binary |
| `bin/board-load`, `bin/board-deploy`, `bin/board-vps`, `bin/board-mummy` | Stepped k6 load with a verdict for each step, the guarded staging deploy, the temporary load-test VPS and the MummyNG comparison run |
| `probes/`, `examples/board/probe.rb` | Requests whose CRuby and native outputs must match byte for byte |

## Versioning and releases

Road follows [Semantic Versioning](https://semver.org). `Road::VERSION` in
[lib/road/version.rb](lib/road/version.rb) is the current version, [CHANGELOG.md](CHANGELOG.md)
records each release, and each release is a `vX.Y.Z` tag. Before 1.0.0 a breaking change
bumps MINOR (0.2.0 -> 0.3.0) and anything else PATCH; from 1.0.0 breaking changes bump MAJOR.

- Every PR adds its lines under `## [Unreleased]`.
- To release, on a branch: `bin/release 0.3.0`. It moves Unreleased under `## [0.3.0] - date`,
  bumps `Road::VERSION`, updates the compare links and commits `chore: Release 0.3.0`.
- A prerelease is `bin/release 0.3.0.pre1`, with the same steps. It sorts below 0.3.0.
- After that PR merges, on main: `bin/release --tag` tags `v0.3.0` and pushes the tag.
- `bin/probe` fails its `meta/version` check when `Road::VERSION` is not the newest release
  in CHANGELOG.md.
- Apps depend on a released gem (`gem "spin-road", "~> 0.7"`), never on main.
- Before tagging, `SPINEL_ROOT=... bin/installed-pair` builds the spin-road and spin-off gems from
  clean exports, installs only those packages into a scratch gem home, and runs
  examples/installed on Rack and natively from that bundle (no downloads, no pushes).
  Pass a spinoff checkout and tag to try another spin-off release.
- `SPINEL_ROOT=... bin/starter-check` does the same for examples/starter: the starter's own
  `bin/check`, then a replay on Rack and natively compared with
  exercises/starter/expected/base.txt. `bin/starter-check --exercise DIR` grades a
  submission of the starter exercise (exercises/starter/README.md).
- `bin/probe --ruby-only > build/ruby-only.json` is the fast CRuby gate: no compiler, every
  probe against probes/expected/. Run it on each supported Ruby (3.3, 3.4, 4.0). When a
  probe's output changes on purpose, `bin/probe --ruby-only --record` rewrites the
  expected files; review that diff like code. docs/contract.md lists what each probe
  guards and which gates run where.
- `SPINEL_ROOT=... bin/cli-check` runs the `road` developer command from the installed
  packages: `road new` (compared with the starter), `road doctor`, `road test` and a
  Rack/native replay, `road generate migration` applied once on restart and its refusals,
  a failing test, and `road build` next to `road-build`. docs/road-cli.md holds a
  transcript.
- `SPINEL_ROOT=... bin/guide-check` runs docs/guide.md from the installed packages
  (spin-off `main`, for `db.fetch_all`): road new, a migration, views and `--check`,
  `road test`, and one replay on Rack and native with a restart, against
  examples/guide/expected.txt.
- `Road::SPINEL` in lib/road/version.rb is the Spinel revision a release is verified on;
  moving it is a Changed line in the CHANGELOG.

## Requirements

- Ruby 4.0.10 and Bundler 4.1.0, which run the whole toolchain (no Python needed)
- a C toolchain and SQLite development headers
- Spinel, built from [rubyspins/spinel](https://github.com/rubyspins/spinel) commit [`befde675d60c2da3b7c79623d037a88dc299922a`](https://github.com/rubyspins/spinel/tree/befde675d6) (`Road::SPINEL` in lib/road/version.rb) following its build instructions. Build the compiler and its runtime packages from that checkout, then set `SPINEL_ROOT` to its absolute directory. The default is a sibling checkout named `spinel`.
- optional: `k6` for load tests (`brew install k6`)

## Verify

    bundle install                # includes the spin-off gem, which Road::SQLite comes from
    SPINEL_ROOT=/path/to/spinel bin/probe > build/matrix.json

`bin/probe` checks the pinned compiler and the version, then runs each parity probe (`probes/road`, `probes/api/*`, `probes/server`, `probes/views`, `probes/road_sqlite.rb`, `examples/board/probe.rb`) on CRuby, compiles it natively within a 30-second budget (60 seconds on hosted GitHub Linux runners; `PROBE_COMPILE_SECONDS` overrides it), and requires the native output to equal the CRuby output byte for byte. It exits nonzero when any check fails. Compiles run `PROBE_JOBS` at a time (default: cores minus two) while the probes themselves run one at a time. Raw logs and binaries live in `build/`.

`bin/probe --edge` is the canary: it moves a separate Spinel checkout (`SPINEL_EDGE_ROOT`, default `../spinel-edge`) to upstream `master`, rebuilds it, and runs the same probes into `build/edge/`. It is advisory. A failure there means master broke something Road relies on (reduce it and report upstream before the next Spinel release), and a new pass can mean a workaround is no longer needed. Road releases pin a Spinel release tag; pin a master commit only when Road needs an unreleased fix, and say why here. Road pins rubyspins/spinel at `befde675d` for the compiler fixes needed by native Jibiki. These cover late Enumerable lowering, destructured array rows, Time formatting beside Net::HTTP, Method defaults, and record `super`, plus PBKDF2 through libcrypto. A fix Road or an app needs goes on the fork first, with upstream `master` merged in; the upstream patches follow.

    git -C /path/to/spinel worktree add --detach ../spinel-edge   # once
    bin/probe --edge > build/edge/matrix.json

To check one probe directly, for example Road's:

    ruby probes/road/probe.rb > build/road-ruby.txt
    $SPINEL_ROOT/bin/spinel --strict-require probes/road/probe.rb -o build/road-probe
    build/road-probe | diff build/road-ruby.txt -

## Working in this repository

Add a probe beside each feature, compare its CRuby output with the actual native executable, and record the compiler revision and any refusals.

The earlier spikes (Roda, Sequel, Iodine and other frameworks under Spinel, the static Roda core, the first native HTTP servers and benchmarks, and the compatibility matrix) live in `notes/research/`, which is local and not committed. The conclusions that still matter are in `docs/`.
