# Ruby on Road Documentation

Plain-Markdown documentation for the `road` gem.

- [Getting Started](getting-started.md) — install, a first app, running it on CRuby, building the native binary, and the migrate/serve entry
- [Guide](guide.md) — one app from `road new` through routes, a migration, views, a booking operation, 401/403/404/409 and a restart
- [The 1.x contract](contract.md) — what is stable, on which runtime, checked by which probe; supported versions; gates; upgrading
- [The road command](road-cli.md) — `road new`, `road generate migration`, `road build`, `road test` and `road doctor`
- [App API](road-api.md) — routes, request and response helpers, filters, handlers, CORS, uploads, and the Sinatra and Roda comparison
- [Sessions](sessions.md) — signed cookies or server-side sessions in SQLite: login rotation, logout, revoking an account, expiry, failures, and moving between them
- [Deploying many apps](deploy-many-apps.md) — `road-build`, one systemd unit, port and SQLite file per app, uploads, and measured memory
- [Running the server](operations.md) — readiness, graceful stop and its deadline, restarts, crashed workers, and jobs
- [A transactional outbox](../examples/outbox/README.md) — work recorded with the change that needs it and delivered after commit by a worker, at least once, with leases and retries
- [Benchmarks](benchmarks.md) — Road against Rails, Sinatra, Hanami and Roda
- [Server PoC](server-poc.md) — milestone M0: a Road + SQLite app load-tested on a 1-vCPU box
- [Blueprint](blueprint.md) — principles, the planned `road` CLI, the Spinel compiler contract and the milestones
- [Why Spinoff, not Sequel](sequel-on-spinel.md), [Herb on Spinel](herb-on-spinel.md), [WebSockets plan](websockets-plan.md)
- [Developing Ruby on Road](../DEVELOPING.md) — layout, toolchain, parity probes, and releases
