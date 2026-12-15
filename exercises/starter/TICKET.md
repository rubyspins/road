# Ticket: unique SKUs

You have the inventory starter (the files in this directory) and the public docs of the
spin-road and spin-off gems. Nothing else: no other repositories, no generators.

Every item gets a stock-keeping unit, unique across the inventory.

- `POST /items` takes `sku`, a non-blank string, next to `name` and `quantity`. Every item
  response includes it: `{"id":2,"sku":"PEN-1","name":"Pen","quantity":3}` (key order is
  yours).
- A missing or blank `sku` is invalid like the other fields:
  `422 {"error":"invalid","fields":{"sku":"is required"}}`, together with any other field
  errors, whose messages stay as they are.
- A SKU that already exists: `409 {"error":"duplicate","sku":"PEN-1"}`, and nothing is
  stored. Two requests racing for the same SKU must not both succeed.
- Existing databases upgrade with a new migration. Items created before SKUs existed keep
  their rows and answer with `"sku":null`. Running the migration again changes nothing.
- Rows survive a restart. Everything works the same on CRuby (puma) and as the native
  binary from `road-build`.

Done means: `bin/check` passes on both runtimes, the test covers the new behavior, and you
have shown a create, a duplicate and a fetch against the running server on both runtimes
(paste the commands and responses). Use a throwaway database; deploy nothing.
