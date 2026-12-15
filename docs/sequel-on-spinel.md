# Sequel on Spinel

Can Road apps use Sequel when they are compiled natively? **No, and porting it is not
worth it.** Road ships its own small Sequel-flavoured layer instead,
[Spinoff](https://github.com/rubyspins/spinoff) (MIT, its own repository), which compiles
today and passes its parity probe.

Measured on 2026-12-09 with Sequel 5.110.0, Spinel `300660eb1` (Road's earlier pin) and Spinel
master `b0c011c47` (Road's pin now) (`spinel 2026.11.29+4545`), macOS arm64.

## What was tried

Each program was compiled with `spinel --strict-require -I <sequel>/lib`, and run on
CRuby for comparison. All four run correctly on CRuby.

| Program | What it exercises | Spinel `300660eb1` | Spinel master `b0c011c47` |
| --- | --- | --- | --- |
| `require "sequel/sql"`, build an identifier | The SQL expression classes | Refused: `sql.rb:1945: include of a module named by an expression, not a constant` | Same |
| `require "sequel/core"`, `Sequel.mock`, `DB[:items].where(id: 1).select(...).order(...).limit(5).sql`, a virtual-row `where { price > 100 }`, `DB.literal` | Dataset DSL and literalization | Refused: `packages/date/date/datetime.rb:808: load model: the alias reading reads the order of two files, one of them loaded at no fixed point`. `--defer-refusals` cannot defer it | Same |
| `require "sequel/model"`, `class Item < Sequel::Model(DB[:items])` | Model layer | **Compiler crash**: Prism assertion in `pm_constant_pool_id_to_constant` | Same |
| `require "sequel"`, `Sequel.sqlite`, create, insert, `get` | SQLite adapter end to end | **Compiler crash**, same assertion | Same |

Notes:

- The `date` package compiles on its own and with `time` and `bigdecimal` in any order;
  the refusal comes from the order in which Sequel's core loads them.
- The crash is a Spinel bug, not a refusal. Compiling each of Sequel's 309 files on its
  own finds three that trigger it (`sequel/model.rb`, `sequel/model/inflections.rb`,
  `sequel/extensions/inflector.rb`). `spinel-reduce` brings it down to Sequel's
  `constantize`, and by hand to:

  ```ruby
  def c(n)
    Object.module_eval("::#{n}")
  end
  ```

  Spinel should refuse a string `module_eval`; instead it aborts. Still there on master.

## Why a port is a lot of patching

The refusals above are only the first ones the compiler reports. Counting the dynamic
features Spinel refuses (string `class_eval`/`module_eval`, `define_method`,
`method_missing`, `instance_exec`, `send`/`public_send` with computed names, runtime
`extend`, `Class.new`/`Module.new`, `const_get`, `instance_variable_set`):

| Layer | Lines | Dynamic sites |
| --- | ---: | ---: |
| Core: `sequel/core`, `sql`, `dataset`, `database`, `connection_pool` | 15,919 | 138 |
| Model: `sequel/model*` | 7,321 | 130 |
| SQLite adapter | 1,553 | 6 |

They are not at the edges; they are how Sequel is built:

- **SQL generation** writes `select_sql`, `insert_sql` and the clause methods with string
  `class_eval` from clause lists (`dataset/sql.rb:267`, `:292`). The join helpers are
  string `class_eval` too (`dataset/query.rb:626`).
- **The block DSL** (`where { price > 100 }`) is `Sequel::SQL::VirtualRow#method_missing`
  (`sql.rb:1932`).
- **Adapters** load through `require "sequel/adapters/#{file}"`
  (`database/connecting.rb:84`); Road requires literal requires.
- **Datasets are customised** by `extend`ing modules at runtime (`with_extend`,
  `extension`, `Database#extend_datasets`).
- **Models**: `Sequel::Model(ds)` is `Class.new`; columns become accessor methods through
  `define_method`; every plugin is `include`/`extend` at runtime.

Patching these means rewriting the SQL generator, the DSL and the model's accessor
machinery, then carrying the fork against upstream. That is a rewrite with Sequel's
names on it.

## Options

| Option | Effort | Result |
| --- | --- | --- |
| Full Sequel port | Rewrite of the core and model, plus a fork to maintain; blocked today by a compiler crash | Familiar API, but not Sequel any more |
| Sequel subset patched in place | Same hotspots: the SQL generator and the DSL are in every query path | Little left of the original code |
| **Own layer with Sequel's dataset API (Spinoff)** | About 280 lines with comments, done | Compiles today, Sequel-shaped, fast |

## Recommendation: Spinoff

[Spinoff](https://github.com/rubyspins/spinoff) is a separate MIT gem, influenced by
Sequel and sharing no code with it: immutable, chainable datasets over its own SQLite
connection (`Spinoff::SQLite`, which Road now uses as `Road::SQLite` from the
`spin-off` gem). Its first version is [rubyspins/spinoff#1](https://github.com/rubyspins/spinoff/pull/1).

```ruby
DB = Spinoff.sqlite("app.sqlite3")
items = DB[:items]
items.where(status: "active").exclude(price: nil).order(:name, Spinoff.desc(:price)).limit(10).all
items.where(id: [1, 2]).update(status: "sold")
```

What it has: `where` with a Hash (equality, `IN` for Arrays, `IS NULL` for nil) or an
SQL fragment with binds, `exclude`, `select`, `order` with `Spinoff.desc`, `limit`,
`offset`, `first`, `all`, `each`, `count`, `get`, `empty?`, `insert`, `update`,
`delete`, `transaction`, and `sql` for reading. Values are always bound; statements are
prepared once per SQL text. Rows are Hashes of Integer, Float, String or nil. Its parity
probe (`bin/probe` in that repository) passes byte for byte on Spinel `300660eb1` and
master `b0c011c47`, and Minitest covers CRuby.

Spinoff is SQL-first, as Sequel's datasets are, and leaves out what needs
metaprogramming:

- **No virtual-row blocks.** Use `where("price > ?", 100)`.
- **No `Sequel::Model`.** Road's plan is generated, typed record classes from the schema
  (`road generate`, [blueprint.md](blueprint.md)): plain classes with real attribute
  methods, written to files, so neither Spinel nor the reader meets `define_method`.
  They will sit on Spinoff datasets.
- **No plugins** and one adapter (SQLite), as Road is SQLite-first.

Next steps, in order of need: joins, `group`/`having`, `returning` and `upsert`
(`INSERT ... ON CONFLICT`), migrations with a schema dump, then the generated records.
For hot paths, a hand-written prepared statement (as `probes/bench/road/app.rb` does)
stays available and is what Spinoff compiles down to anyway.

## Spinel bugs found on the way

| Bug | Reproducer | `300660eb1` | master `b0c011c47` | Road's workaround |
| --- | --- | --- | --- | --- |
| A string `module_eval` aborts the compiler (Prism `pm_constant_pool_id_to_constant` assertion) instead of being refused | `def c(n) = Object.module_eval("::#{n}")` | Crash | Crash | None needed (Road does not do this). Cause: any `eval`/`class_eval`/`module_eval` of an interpolated String whose static text does not parse (`"::#{n}"` reads as `::x`). A fix that refuses it instead, with a test in `test/reject/`, is on a local Spinel branch, `fix/eval-interpolated-constant-path`; with it Sequel's model layer reaches the same `date` refusal as `sequel/core`. Not yet sent upstream |
| `case x when CONST` never matches when another namespace defines a constant of the same name | `class A; INTEGER = 1; end; module M; INTEGER = 1; def self.v(t) = (case t when INTEGER then :int else :other end); end; M.v(1)` returns `:other` | Miscompiles | Fixed | None: Road pins `b0c011c47` |
