# ADR-0019: JSON path indexes

## Status

Accepted (2026-12-23). Extends [ADR-0005](0005-indexes-first-class-with-tags.md)
and takes JSON indexing out of the exclusions in
[ADR-0007](0007-target-backends.md).

## Context

`JSON::Any` fields (ADR-0015) could be stored but not queried by content
without raw SQL and a full table scan.

## Decision

Index one value at a declared key path, and query it with a matching predicate:

```crystal
json_index 2, :data, [:user, :email]

Event.where(Q.json_eq(:data, [:user, :email], "a@example.com"))
```

- **SQLite** indexes `json_extract(data, '$."user"."email"')`.
- **PostgreSQL** indexes `(data #> '{"user","email"}')` as B-tree. Values are
  compared as JSONB, so `42` and `"42"` differ, as they do on SQLite.
- `nil` matches a missing key and a JSON null.
- Paths are literals in the SQL, because an expression index is used only if the
  query has the same expression. Keys containing quotes or backslashes are
  rejected; the rest is quoted.
- The named-query check (ADR-0006) treats the path as one column, written
  `data->user->email`.

## Consequences

- Only equality is supported. Ranges, containment and array elements are not.
- Path keys address objects. A numeric key is an array index on PostgreSQL but
  an object key on SQLite, so array positions are not portable.
- SQLite returns JSON booleans as 1 and 0, so `true` also matches the number 1.
- PostgreSQL cannot store B-tree entries above about 2.7 kB. Writing a larger
  value at an indexed path fails.

## Alternatives Considered

- **GIN index on the whole document.** Answers containment queries for any path,
  but SQLite has no counterpart.
