# A worker name can be reused after a restart. Only the current attempt may finish.
require_relative "../../examples/outbox/outbox"

db = Spinoff.sqlite(":memory:")
Outbox.migrate(db)
Outbox.book(db, "mei")
old = Outbox.claim(db, "worker")
db.write("UPDATE outbox SET lease_until = 0", [])
puts "expired ack: #{Outbox.ack(db, old, "worker")}"
current = Outbox.claim(db, "worker")
puts "old retry: #{Outbox.retry_later(db, old, "worker", "slow")}"
puts "old ack: #{Outbox.ack(db, old, "worker")}"
puts "current ack: #{Outbox.ack(db, current, "worker")}"
puts Outbox.summary(db)
db.close
