# ADR-0024: Prometheus metrics

## Status

Accepted (2026-12-25).

## Context

An application cannot see how busy the connection pool is, how long queries
take or how often they fail. On SQLite the pool does not tell much anyway: it
has one writer, and all others wait for its lock.

Applications without Prometheus must not get another dependency.

## Decision

`require "prostore/prometheus"` adds `Prostore::PrometheusCollector`. The shard
`prometheus` is only a development dependency of prostore; applications that use
the collector add it themselves.

- **Measured in crystal-db.** Models, bulk writes, migrations and applications
  all call crystal-db directly, so wrapping `Prostore::Connection` would miss
  most of it. The file extends `DB::Statement` with the macro that crystal-db
  has for this, and `DB::ResultSet`.
- **Rows are part of a query.** SQLite computes a row when it is asked for, and
  also reports errors then. The time of each `move_next` is added up, and
  recorded when the result is closed. What the application does with the rows is
  not included.
- **The table is opt-in.** Each table multiplies the series. `tables:` takes a
  list or `:all` for the models. Names found in SQL are only used if they were
  chosen, so SQL cannot create series.
- **The writer of SQLite** is observed with `sqlite3_txn_state` after each
  statement. It is right for savepoints, `BEGIN IMMEDIATE` and transactions that
  SQLite rolls back itself, which the text of the SQL does not tell.
- Neither SQL, values nor the URL are exported. A scrape runs no SQL.

## Consequences

- With the file loaded, statements of databases without a collector cost one
  comparison. Otherwise it is about 0.2 µs for each query and 0.05 µs for each
  row.
- Without `immediate`, waiting for the lock cannot be told apart from the first
  write, as both happen in one call of SQLite.
- There is no gauge for waiting writers: SQLite blocks the thread while it
  waits, so a scrape would hardly ever see one.
- `sqlite3_txn_state` needs SQLite 3.34 (2020).
- It depends on how crystal-db closes results. The specs run against the
  drivers of both databases.
- Working on prostore itself needs Crystal 1.22, because of the shard
  `prometheus`. Using prostore does not.
