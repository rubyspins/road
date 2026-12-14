# A booking and the work it owes (the outbox): written in one transaction, so neither
# exists without the other.
Spinoff.migration(1) do |schema|
  schema.create_table(:bookings) do |t|
    t.primary_key :id
    t.string :guest, null: false
  end
  schema.create_table(:outbox) do |t|
    t.primary_key :id
    t.string :key, null: false, unique: true     # the idempotency key the receiver sees
    t.string :payload, null: false
    t.string :status, null: false                # pending, sent or failed
    t.integer :attempts, null: false, default: 0
    t.integer :available_at, null: false         # epoch seconds: not before (retry backoff)
    t.string :lease_owner                        # the worker holding it, while leased
    t.integer :lease_until                       # epoch seconds: the lease expires
    t.string :last_error
  end
end
