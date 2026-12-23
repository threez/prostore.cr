# ADR-0022: `save` writes only changed columns

## Status

Accepted (2026-12-23).

## Context

`save` on a stored record wrote every loaded column. If two processes loaded the
same record and changed different fields, the later `save` wrote back the old
value of the other field. The first change was lost without an error.

## Decision

An UPDATE contains only the fields whose value differs from the one that was
last read or written.

- Each record remembers its fields as they are stored, and `save` compares them.
  This also finds assignments to `@field` that bypass the setter.
- Values that cannot change in place, such as numbers, strings and times, are
  remembered as they are. This copies a reference or a few bytes.
- JSON and arrays are remembered as text and bytes as a hash, to find changes
  inside of them. SQLite returns the text anyway; on PostgreSQL it is generated
  when the record is loaded. A text that differs only in its format is not a
  change.
- If nothing has changed, `save` runs no statement.
- In a transaction, written fields count as stored only after the commit. Until
  then, and after a rollback, `save` writes them again. A retry after a rollback
  is therefore complete.
- If the block ends the transaction itself (`tx.commit`, `tx.rollback`, `break`),
  the outcome is not known. The fields are written again, which is safe.

## Consequences

- Changes to different fields of a record no longer overwrite each other.
  Changes to the same field still do: the last one wins. This is not optimistic
  locking.
- Fields that depend on each other can come from different writers. Use a
  transaction or `update_all` with a condition if they have to match.
- `save` without changes does not notice that the row was deleted.
- Setting a field to the value it already had does not overwrite a newer value in
  the database. Use `update_all` to write it in any case.
- A record needs more memory: 184 instead of 120 bytes for six simple fields, and
  the text of JSON and arrays. Loading takes about as long as before on SQLite.
  Saving one changed field takes 28% less time.

## Alternatives Considered

- **Track assignments in the setters.** Cheaper, but `record.tags << "x"` and
  `@name = ...` in a model method would be lost silently.
- **A hash per field.** The first implementation. Loading records with JSON and
  long texts took 78% longer. `Object#hash` is also the same for some different
  integers, such as 3 and `Int64::MAX`, so a change could have been missed.
- **A version column (optimistic locking).** Detects conflicts on the same field
  as well, but needs a column and error handling in every application. It can be
  added on top.
