# ADR-0021: Bulk writes

## Status

Accepted (2026-12-23).

## Context

Models could only write one record at a time. Changing or deleting many rows,
inserting a list and "insert or update" needed raw SQL, which bypasses the
conversion of enums, UUIDs and other types.

## Decision

```crystal
User.where(active: false).update_all(role: Role::Guest)
User.where(active: false).delete_all
User.insert_all(users)
Setting.upsert_all(settings, on: :key, update: [:value])
```

- **`update_all` and `delete_all`** are one statement on a query and return the
  number of rows. With joins, search, `limit` or `offset`, the rows are selected
  by primary key in a subquery, because neither database supports all of these
  in `UPDATE` and `DELETE`.
- `update_all` accepts `SQL.expr`, so counters can be changed without reading
  them first.
- **`insert_all`** applies defaults, sets ids and marks the records as persisted,
  like `save`.
- **`upsert_all`** uses `ON CONFLICT`. `on` has to be the primary key or a unique
  index without `where`. An existing row keeps its primary key.
- `insert_all` and `upsert_all` write all rows or none, in one transaction with
  up to 256 rows per statement. Batch sizes are powers of two, because the
  drivers keep every distinct statement they prepare.

## Consequences

- `update_all` and `delete_all` do not touch records in memory.
- `upsert_all` does not set ids on the records. Databases return ids of inserted
  and updated rows without saying which is which. Load the records again.
- Two records with the same `on` values in one `upsert_all` raise. PostgreSQL
  rejects this, SQLite would let the last one win.
- Without `update:`, all fields except `on` and the primary key change,
  including ones that hold a default. List the fields to keep, for example, a
  creation time.
- Ids are matched by order. PostgreSQL assigns them in the order of the rows, so
  the returned ids are sorted. SQLite assigns consecutive ids in one statement,
  so they follow from the last one.

## Alternatives Considered

- **`insert_all` on hashes.** No type checks, and defaults would not apply.
- **`INSERT OR REPLACE` on SQLite.** It deletes the old row, which cascades to
  rows that reference it.
