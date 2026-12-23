# ADR-0020: Transactions belong to the fiber

## Status

Accepted (2026-12-23).

## Context

`conn.transaction { |tx| ... }` checked out one connection, but `save`,
`destroy` and queries took another one from the pool. Their writes were
committed at once and survived a rollback, without any error. On a pool with a
single connection, such as in-memory SQLite, they waited for a connection that
the block itself was holding.

## Decision

`Connection#transaction` remembers the transaction for the current fiber. While
the block runs, everything the fiber does through this `Connection` uses the
connection of the transaction: `save`, `destroy`, queries, and `exec`, `scalar`,
`query_*` and `with_connection`.

- The connection is looked up when a statement runs, not when a query is built.
- A nested `transaction` is a savepoint. It can roll back on its own.
- An exception rolls back and is raised again. `DB::Rollback` rolls back without
  raising.
- `Builder#each` reads all rows before it calls the block, because the block
  uses the same connection. Outside a transaction it still streams.
- `transaction(immediate: true)` takes the write lock of SQLite at the start. A
  transaction that has read cannot wait for the lock, because its data could be
  outdated by then; SQLite reports "database is locked" at once. It is not the
  default, because it also makes transactions that only read wait for each other.
  A nested transaction can use it only if the outermost one does.
- Migrating inside a transaction raises. Migration steps commit one by one
  (ADR-0009).

## Consequences

- Existing code inside `transaction` blocks becomes atomic without changes. Code
  that relied on a write surviving the rollback, such as an audit log, has to
  use `conn.db` or another fiber.
- A nested `transaction` no longer commits independently of the outer one.
- Fibers started in the block are not part of the transaction.
- Models use `Prostore.default_connection`. A transaction on another
  `Connection` does not include them.
- Transactions started on `conn.db` directly are not tracked.
- A rollback does not reset objects in memory. A record saved in the block keeps
  its id and `persisted?`; a destroyed one counts as not persisted.

## Alternatives Considered

- **Pass the transaction to every call** (`user.save(tx)`). Explicit, but a
  forgotten argument is the same silent bug as before.
- **Yield a connection to use for models.** Same problem, and named queries
  would need a parameter as well.
- **Raise when a model is used inside a transaction.** Safe, but leaves models
  without transactions.
