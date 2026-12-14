# A transactional outbox

Work that must follow a database change (a confirmation mail, a webhook, a payment
capture) is recorded in the same transaction as the change, and a separate worker does
it after commit. A booking can never exist without its confirmation being owed, and a
worker can resume pending deliveries after a process crash. Plain Ruby over Spinoff and `Road::Worker`, on CRuby
and as one native binary.

| File | What it is |
|---|---|
| [db/migrations/001_create_bookings_and_outbox.rb](db/migrations/001_create_bookings_and_outbox.rb) | `bookings`, and `outbox`: an idempotency key, the payload, status, attempts, a retry time and a lease |
| [outbox.rb](outbox.rb) | `book`, `claim`, `ack`, `retry_later`, `work_one`, and `Sink`, a receiver that writes one file per key |
| [app.rb](app.rb) | the program: `migrate`, `book NAME`, `once WORKER`, `drain WORKER`, `work WORKER`, `status` |
| [check.rb](check.rb) | every case below, against CRuby or the native binary |

```sh
bundle exec ruby examples/outbox/app.rb migrate
bundle exec ruby examples/outbox/app.rb book mei
bundle exec ruby examples/outbox/app.rb work w1        # Ctrl-C or SIGTERM stops it after its pass
SPINEL_ROOT=... bundle exec road-build examples/outbox/app.rb -o build/outbox   # the same, natively
ruby examples/outbox/check.rb build/outbox             # or: ... check.rb bundle exec ruby examples/outbox/app.rb
```

## The recipe

1. **Record.** `book` inserts the booking and its outbox row in one `transaction(immediate: true)`.
   Either both commit or neither does: an error after the inserts leaves no row of
   either (`check.rb`: "a failed booking records no work").
2. **Claim, briefly.** A worker claims the oldest due row in its own short immediate
   transaction: it sets `lease_owner`, `lease_until = now + 30 s` and counts the attempt.
   The UPDATE repeats the SELECT's condition, so two workers never hold one row
   ("two workers, twenty bookings": twenty deliveries, none twice).
3. **Deliver outside any transaction.** The network call never holds the write lock, so
   bookings keep committing while a receiver is slow.
4. **Acknowledge** with `status = 'sent'`, only while still holding the lease.
   Match the worker name and attempt number and check the expiry for every completion,
   including retries. A restarted worker can reuse a name. An old delivery can overlap
   its replacement, so the receiver still needs to deduplicate.
5. **Retry or give up.** A failed delivery releases the lease and sets `available_at` to
   `now + 10 s × attempts`. A reported failure on attempt three or later marks the row `failed`, and stays there for a
   person to look at. A crash without a reported result leaves the row reclaimable even after three attempts.
6. **Recover abandoned work.** A worker that dies holding a lease loses it when the lease
   expires, and any worker takes the row then ("a worker dies holding a lease").

## At least once

A worker can die after the receiver accepted a delivery and before it acknowledged it.
The row is still leased, its lease expires, and another worker delivers it again ("a
worker dies after delivering, before acknowledging": the receiver saw `booking-1`
twice). No outbox can avoid this without the receiver's help, so every delivery carries
an idempotency key (`booking-1`), and the receiver stores by it: `Sink` writes
`booking-1.txt` with a rename, so a repeat replaces the same file. With a mail or HTTP
provider, send the key as its idempotency key (an `Idempotency-Key` header, a
`Message-ID`) where it supports one.

## Running it

Run the worker as its own process beside the server, under the same service manager
([docs/operations.md](../../docs/operations.md)). `Road::Worker` lets the pass in progress
finish on SIGTERM and exits 0, and a restart continues with the next due row ("SIGTERM and
a restart"). Several workers may run at once. `Road::Worker` is experimental in the
contract; the outbox itself is plain SQL and needs nothing else from Road.

`OUTBOX_CLOCK_OFFSET`, `OUTBOX_CRASH` and `OUTBOX_SINK_FAIL` exist only so `check.rb` can
step past leases and backoffs, stop a worker at a chosen point and make the receiver
refuse. `bin/probe` runs `check.rb` on CRuby and against the native binary, and the
outputs must match.
