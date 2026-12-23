# ADR-0018: Full-text search indexes

## Status

Accepted (2026-12-23). Extends [ADR-0005](0005-indexes-first-class-with-tags.md)
and takes full-text search out of the exclusions in
[ADR-0007](0007-target-backends.md).

## Context

SQLite and PostgreSQL both have full-text search, but with different storage,
query syntax and ranking. Applications could add FTS5 by hand, but a SQLite
table rebuild dropped the sync triggers, so the search index silently went
stale.

## Decision

A search index is an index of another kind. It shares the tag space, the
`reserved_index` lifecycle and the rule that definition changes need a new tag.

```crystal
search_index 1, [:title, :body], language: :english

Post.search(%(crystal "fast programs" compil*)).limit(20)
```

- **Fields** must be `String`; the primary key must be `Int32` or `Int64`,
  because FTS5 refers to rows by integer.
- **SQLite** creates an FTS5 external-content table named like the index, plus
  insert, update and delete triggers. Existing rows are indexed on creation.
- **PostgreSQL** creates a GIN index on a `to_tsvector` expression,
  concurrently like other indexes. The table gets no extra column.
- **Query text** has one small syntax: all words must occur, `"..."` is a phrase
  and `word*` a prefix. Everything else is text. The library builds the native
  query, so user input cannot cause syntax errors or use operators.
- **Order** is by relevance (`bm25` / `ts_rank`), then primary key, unless
  `order_by` is given.
- **Language** defaults to `:simple`, which does not stem. PostgreSQL accepts
  the name of any installed text search configuration.
- **Rebuilds** on SQLite re-create all triggers of the table.
- **Renames** of a field or the primary key keep the tag. FTS5 refers to columns by
  name, so SQLite drops the index before the rename and builds it again.
- **Drift**: an index that lost its FTS table or a trigger is recreated.

## Consequences

- Results are similar on both backends, not identical. Ranking differs, and
  PostgreSQL languages ignore stop words: a search for only "the" finds nothing.
- FTS5 can stem only English. With other languages SQLite matches whole words.
- On SQLite, `INSERT OR REPLACE` in raw SQL skips the delete trigger unless
  `PRAGMA recursive_triggers` is on, which leaves stale index entries.
- Adding a search index to a large SQLite table holds the write lock while the
  rows are indexed.

## Alternatives Considered

- **Generated `tsvector` column on PostgreSQL.** Faster ranking, but adding it
  rewrites the table under an exclusive lock and drift detection would see an
  undeclared column.
- **Passing native query syntax through.** Not portable, and user input can
  raise syntax errors.
