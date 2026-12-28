# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.16.1] - 2026-12-28

### Changed

- The Prometheus collector is now tested with `prometheus` 0.4. The development dependency allows all later 0.x versions;
  the library code did not change.

## [0.16.0] - 2026-12-28

### Added

- `Prostore.normalize_decimals` converts decimals that SQL of your own wrote to a SQLite database, such as `10` instead
  of `10.0`, so that searches find them.

### Changed

- **The next migration changes the default of `BigDecimal` fields** such as `default: 10` or `default: "1.50"`. On SQLite it
  rebuilds the table and converts its rows (see below), so take a backup first. `CHECK` and other constraints that you
  added to the table by hand are lost, as in every rebuild. If a unique column has the same number twice, as `10` and `10.0`, the
  migration stops with an error and changes nothing. On PostgreSQL only the default is set again.
- Finish a migration that is in progress before you update, and do not run older versions against the database
  afterwards: they would change the default back.

### Fixed

- SQLite: searches find decimals that a default or a backfill of the database filled in. They were stored as `10` instead
  of the `10.0` that `save` writes, and SQLite compares the text. Rows of fields that have such a default are converted
  by the next migration. For others (only a `backfill:`, or a default that was changed since) call
  `Prostore.normalize_decimals` once.
- SQLite: `where(price: 10)`, `where(price: "10")` and `update_all(price: 10)` work with `BigDecimal` fields. Before, they
  missed the rows written by `save`, or wrote a value that `where(price: BigDecimal.new(10))` missed.
- SQLite: decimals edited in the web interface or `prostore tui` are stored in the same form as by `save`.
  `21.50` is shown as `21.5` afterwards.

## [0.15.2] - 2026-12-27

### Changed

- Allow `sqlite3` 0.24, and with it `db` 0.15 and `pg` 0.32.

### Fixed

- `prostore tui`: letters typed into a search are no longer taken as shortcuts. Before, `q` closed the program, `h`
  hid the sidebar, and `n` and `d` were ignored when searching for a record to reference.
- `prostore tui`: deleting the last record of a list from its details no longer crashes the next key press.
- `prostore tui`: following or picking a reference works if the foreign key references another column than the primary
  key (`references_fields:`). Before, following opened another record or none, and picking stored the wrong value.
- The search of the web interface and of `prostore tui` finds `%`, `_` and `\` literally. Before, `a_b` also found
  `axb`.
- SQLite: a migration no longer aborts with a lost lease if one of its steps holds the write lock for more than a
  minute, for example a slow backfill.
- `Prostore.setup` closes its connections if the migration fails.
- SQLite: a field with a computed default (`:CURRENT_TIMESTAMP`, `SQL.expr(...)`) can be added to a table with rows.
  Before, the migration failed with "Cannot add a column with non-constant default".
- Fields of type `Array(UUID)` and `Array(BigDecimal)` compile, as the README says.

## [0.15.1] - 2026-12-27

### Fixed

- If a node of a replicated database misses changes, the error `Diverged` advises to use a backup of another node. Before, it
  said to delete the database, but an empty node is not always accepted. See "From a single instance to a cluster" in the
  README.

## [0.15.0] - 2026-12-25

### Added

- `Prostore::Raft` replicates a SQLite database to several nodes, so that it survives the loss of a minority of them.
  Every node can read and write. It is optional: add the shard [raft](https://github.com/threez/raft.cr) to your
  application and `require "prostore/raft"`. See "Replicated SQLite" in the README.

### Fixed

- After a transaction whose COMMIT failed, for example because of a deferred foreign key, the connection went back to
  the pool with the transaction still open. On SQLite, later writes then reported success but were lost, and on both
  databases the next `transaction` failed with "There is an existing transaction in this connection".
- If SQLite rolls back a transaction by itself, for example because the disk is full, `transaction` raises that error
  instead of "cannot rollback - no transaction is active".

## [0.14.0] - 2026-12-25

### Added

- `Prostore::PrometheusCollector` exports the connection pool, the duration and errors of queries, and how busy the
  single writer of SQLite is. It is optional: add the shard [prometheus](https://github.com/threez/prometheus.cr) to your
  application and `require "prostore/prometheus"`. See "Prometheus metrics" in the README.

### Fixed

- A program that calls `Prostore.setup` or `Prostore.migrate` but has no model yet compiles. Before, it failed with
  "undefined method 'prostore_schema'".

## [0.13.0] - 2026-12-24

### Added

- Web interface to browse and edit the database, with `require "prostore/web"`. It can be part of an existing
  `HTTP::Server` or run on its own, and has an optional password. See "Web interface" in the README.
  It searches with the `search_index` of a table, deletes several records at once, exports lists as CSV and creates
  backups to download.
- `prostore web` serves the same interface from the command line.

### Changed

- `prostore browse` no longer changes or deletes rows of tables whose primary key has several columns. Before, it used
  only the first of these columns and could change other rows too.

### Fixed

- `prostore browse` stored an edited bool as text on SQLite. Models could then no longer read the row.
- `prostore browse` shows JSON columns on PostgreSQL as JSON.

## [0.12.0] - 2026-12-24

### Fixed

- Drift detection notices an index whose columns or `where:` condition were changed outside of prostore. Before, only a
  changed `UNIQUE` flag was noticed. On PostgreSQL, a condition that was replaced by another one is still not noticed.
- An index that was renamed outside of prostore is renamed back. Before, it was created a second time.

## [0.11.0] - 2026-12-24

### Changed

- If a field is renamed, the `where:` of a partial index must use the new name in the same migration. Before, the old
  name was accepted, although a new database could not be created with it.

### Fixed

- A field that is part of the `where:` condition of a partial index can be renamed without a new tag.

## [0.10.0] - 2026-12-23

### Added

- `find_each` on queries reads all rows in batches by primary key, also inside a transaction.
- `conn.transaction(immediate: true)` takes the write lock of SQLite at the start. Use it for transactions that read
  before they write: they could fail with "database is locked", regardless of `busy_timeout`.

### Changed

- Records need less memory: 184 instead of 224 bytes with six simple fields.

### Fixed

- A field that is part of a search index can be renamed without a new tag. On SQLite the index is built again.
- On SQLite, renaming the primary key of a table with a search index broke the index.

## [0.9.0] - 2026-12-23

### Changed

- `save` updates only the fields that have changed. Two processes that change different fields of the same record no
  longer overwrite each other (ADR-0022). Without changes, `save` runs no statement, so it does not raise if the row was
  deleted. Records need more memory.
- Records with `Time` fields load faster on SQLite.

### Fixed

- A field that has an index can be renamed. The migration stopped with "column set changed" before, unless the index got a
  new tag. Search indexes still need one.
- On SQLite, a migration could stop with "database is locked" when another process started at the same time, regardless of
  `busy_timeout`.

## [0.8.0] - 2026-12-23

### Added

- Bulk writes: `update_all` and `delete_all` on queries, `Model.insert_all` and `Model.upsert_all` (ADR-0021).
- `pluck`, `sum`, `avg`, `min` and `max` on queries, for example `User.all.pluck(:email, as: String)`.

### Changed

- Index and constraint names of more than 63 bytes are shortened to their beginning and a hash. The first
  migration after upgrading renames such indexes; on SQLite this builds them again.
- Drift detection checks foreign keys. A dropped or renamed one is created again, which fails if rows violate it. A
  changed one raises `DriftError`. Such changes were ignored before, so the first migration after upgrading may find
  earlier ones.

### Fixed

- PostgreSQL cuts names after 63 bytes. An index with a longer name caused a new migration on every start, a second index
  with the same first 63 bytes was never created, and adding members to an enum column could fail. The next
  migration repairs existing databases; creating a missing unique index fails if there are duplicates.
- An index that was dropped in the database and renamed in the model is created under its new name.
- The TUI shows rows in the order of the primary key. Without an order, pages could repeat or skip rows.

## [0.7.0] - 2026-12-23

### Added

- Full-text search: `search_index 1, [:title, :body], language: :english` and `Model.search("text")`, with FTS5 on
  SQLite and a GIN index on PostgreSQL (ADR-0018).
- JSON indexes: `json_index 2, :data, [:user, :email]` and `Q.json_eq(:data, [:user, :email], value)` (ADR-0019).

### Changed

- A nested `conn.transaction` is a savepoint of the outer one instead of an independent transaction. Migrating inside a
  transaction raises.
- `exists?` and `empty?` stop at the first row instead of counting all. The model schema is built once, which saves some
  memory per query.
- A changed `default:` is applied to the database. It was ignored before, so the first migration after upgrading may
  catch up on earlier changes; on SQLite this rebuilds the table.
- Changing the columns, target or actions of a foreign key raises `SchemaError` and asks for a new tag. It was ignored
  before.
- `prostore migrate abort` fails for finished and unknown migrations.
- The index check of named queries includes `Q.eq`, `Q.null?`, `Q.not_null?` and predicates nested in `Q.all`, `Q.any`
  and `Q.not`. Queries that passed before may now need an index.
- `save` raises if the record was deleted in the meantime, and `persisted?` is false after `destroy`.
- On SQLite, comparing a `BigDecimal` by size (`Q.lt`, `Q.gt`, ranges) raises, because decimals are stored as text there.
- Custom adapters: `insert_returning_id` with an argument array takes `id_column`. `Query::Builder.new` takes a
  `Connection` instead of an adapter and a database.

### Fixed

- `save`, `destroy`, queries and raw SQL inside `conn.transaction` take part in the transaction. Before, a rollback did
  not undo them (ADR-0020).
- PostgreSQL: schemas other than `public` and mixed-case table names work.
- PostgreSQL: composite foreign keys are introspected correctly, and a foreign key is created even if another table has
  one with the same name.
- PostgreSQL: members can be added to enum columns that were renamed by an older version.
- `prostore backup` uses `.pgpass` if the URL has no password, and passes `sslmode` and the other TLS options to `pg_dump`.
- `UUID` primary keys work with `find`, `save` and `destroy`. `Int32` auto-increment keys work, and on PostgreSQL the key
  no longer has to be named `id`.
- `where` and the `Q` helpers accept enum, `UUID`, `BigDecimal` and `JSON::Any` values.
- `foreign_key references:` uses the `table_name` of the target model.
- `count` respects `limit` and `offset`, and works with `order_by` on PostgreSQL. `offset` works without `limit` on
  SQLite. `where` works with `joins` if both tables have the column.
- Defaults and backfills can be enum members; `BigDecimal`, `UUID` and `JSON::Any` fields accept literal defaults, and
  number literals may have a type suffix such as `5_i64`.
- A model with only an auto-increment key can be inserted.
- Columns can be removed together with their indexes and foreign keys in one release.
- Column and index names can be reused or swapped in one release, for example to replace an index by one on the same
  columns.
- A crash can no longer leave an applied step marked as unfinished, or a migration without steps.
- After aborting a migration that was adding a non-null column, the next migration finishes the column instead of
  failing with `DriftError`.
- Processes that boot at the same time plan only one migration, and a runner that lost its lease no longer changes the
  state of the migration.
- Crystal-lambda backfills work on tables with `Bool` and other converted fields and can return enums, `UUID` and
  `BigDecimal`. A lambda that returns nil raises instead of looping forever.
- Renaming an enum column on PostgreSQL also renames its `CHECK` constraint.
- SQLite table rebuilds keep the `AUTOINCREMENT` counter, so ids of deleted rows are not reused.
- `where(field: enum_value)` (also arrays and ranges of enum values) compiles and converts the value to
  the column's storage form, like `save` does: the wire name for `enum_string` columns, the integer for
  `enum_int` columns. Previously it failed with "can't cast ... to DB::Any".
- SQLite table rebuilds (added enum member, `NOT NULL`, foreign-key changes) no longer delete or change rows in
  tables that reference the rebuilt table. `foreign_keys` is off during the rebuild and the rebuilt table is checked
  before the commit. The `MigrationError` for `NOT NULL` on a referenced table is gone, because this now works.
- SQLite table rebuilds keep the enum `CHECK` constraints of all columns and the names of foreign keys, and no longer
  fail when a column has an expression default such as `lower('ABC')`. If an earlier rebuild dropped a `CHECK`, the
  next one restores it, and fails with "CHECK constraint failed" if invalid values were stored in the meantime.
- SQLite table rebuilds keep the triggers of the table.
- An enum column added with a separate `backfill:` gets its `CHECK` constraint.
- Crystal-lambda backfills read columns by name. They received swapped values when fields were not declared in tag
  order.
- Drift detection renames an unmanaged column back only if its type, nullability and primary-key flag match the
  missing column. Otherwise it raises `DriftError`.
- `save` on a record loaded with `select` writes only selected or assigned fields, and raises if the primary key was
  not selected. It used to set the other columns to `NULL`.
- SQLite inserts return the right id when the pool has several idle connections.
- Drift detection and the TUI no longer fail on SQLite tables with an expression index.
- The TUI saves only edited columns and does not save while a field is invalid. Saving used to replace binary values
  with text; they are now shown and edited as hex.

### Security

- Field and table names in queries are quoted correctly. A name from user input, for example in `order_by`, could
  inject SQL.

## [0.6.0] - 2026-12-21

### Added

- `adapter:` option on `Connection.open`, `Prostore.connect` and `Prostore.setup` (`:sqlite`,
  `:sqlite_service`, `:postgres`) to choose the SQL dialect when the URL scheme does not say (a custom
  crystal-db driver).
- `Adapter::SQLite::ServiceAdapter` (`adapter: :sqlite_service`): SQLite behind the freebsd.cr SQLite service
  (`freebsd-sqlite` crystal-db driver). `Prostore::Model` CRUD works through the service, also in a Capsicum
  sandbox; no `PRAGMA` per connection, row ids from the exec result, introspection and backup raise a clear error.

## [0.5.3] - 2026-12-21

### Fixed

- A relative SQLite path (`sqlite3://app.db`) is made absolute when the
  connection is opened. SQLite resolves a relative name with `getcwd(2)` on
  every connection, and the pool opens connections lazily: in a process that
  entered a Capsicum sandbox (`cap_enter`) after `Prostore.setup`, the first
  connection worked and the ones opened later failed with an empty
  `DB::ConnectionRefused`. The path is also resolved correctly when the
  working directory changes after opening.
- Opening a relative path while already in capability mode raises a
  `Prostore::Error` that asks for an absolute path, instead of an empty
  `DB::ConnectionRefused`.

### Added

- `Prostore::Connection.absolute_sqlite_url(url)`: the URL rewrite above
  (absolute paths, `:memory:` and PostgreSQL URLs are returned unchanged).
- README section "Capsicum sandbox (FreeBSD)": using prostore with the
  in-process SQLite VFS and with the SQLite service process of freebsd.cr.

## [0.5.1] - 2026-10-11

### Changed

- Bumped the `ameba` development dependency from `~> 1.6.0` to `~> 1.7.0`.
- Refreshed the `tui` dependency (`~> 0.5.0`) to pick up its own ameba 1.7.0
  upgrade; no public API changes, no code changes required here.
- `lib/ameba/bin/ameba`'s Makefile rule now runs `shards build ameba` after
  `shards install`, since ameba 1.7.0 dropped its `postinstall` build hook.
- CI (`.github/workflows/ci.yml`): added explicit "Build ameba" and "Lint"
  steps to the `lint` job (ameba was previously configured via `.ameba.yml`
  but never actually run in CI); pinned Crystal to `1.20.2`.

### Fixed

- Resolved ameba 1.7 lint findings without changing behavior:
  `Style/RedundantNilInControlExpression`, `Style/HeredocIndent`,
  `Performance/TimesMap`, `Style/MultilineCurlyBlock`
  (`src/prostore/tui/widgets/record_detail.cr`,
  `src/prostore/tui/widgets/record_grid.cr`).
- Silenced one `Lint/UselessAssign` false positive in
  `spec/integration/shared/backup_spec.cr` with an inline
  `# ameba:disable` comment — the assignment seeds a cleanup variable used
  in an `ensure` block if the following call raises.
