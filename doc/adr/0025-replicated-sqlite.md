# ADR-0025: Replicated SQLite

## Status

Accepted (2026-12-25).

## Context

Several instances of an application on different machines should share a SQLite
database, all read and write it, and survive the loss of a machine.
[raft.cr](https://github.com/threez/raft.cr) provides the replicated log.

Applications that do not need it must neither get another dependency nor become
slower.

## Decision

`require "prostore/raft"` adds `Prostore::Raft.open`. The shard `raft` is only a
development dependency. Everything is in subclasses of the classes of the
sqlite3 driver, so other connections run the same code as before.

**Changed rows are replicated**, recorded with the session extension of SQLite,
one command of raft for each transaction. The alternatives:

- A **VFS**, or the pages of the WAL, would copy everything without special
  cases. But the commit would have to wait for the other nodes inside a C
  callback, while SQLite holds its locks and Crystal would switch fibers. It
  also needs a complete VFS with shared memory, and does not help with writing
  on every node.
- **Repeating the SQL** makes copies differ silently with `random()`, the time, or
  a missing ORDER BY.

**One write lock for the cluster**, given out by the leader. The node that has it
runs the transaction on its own copy, so blocks with application code work on
every node. Merging concurrent transactions afterwards would lose updates and
create the same auto-increment ID twice.

**The lock is for speed, the version for correctness.** Each command names the
version of the database that it is based on. If that is not the current one, all
nodes skip it alike. So a lost lock, a second leader, a repeated command or the
replay of the log after a crash cannot do harm. The version is stored in the
table `__prostore_raft`, in the same transaction as the rows.

**The writer commits when its command comes back** from the log. Until then nobody
reads unconfirmed data. Only this decides on the result, not the answer of the
leader, so a command can be sent again to a new leader.

**SQL text is used where there are no rows**: schema changes and writes to virtual
tables. Migrations mix both, so a command is a list of segments.

**Refused instead of wrong:** tables without a primary key, which the session
extension ignores, and triggers that write to other tables, whose effect would
appear twice. SQLite's authorizer reports both when a statement is prepared. It
also turns off the shortcut for `DELETE` without `WHERE`, which the session
extension can miss.

**Older versions of SQLite** (seen in 3.46, not in 3.49) record NULL as the old value of a
column that was added with a default. When applied, this difference is accepted, but no
other. Setting such a column to NULL is not recorded at all, so it is refused if a test at
the start shows that SQLite does this.

## Consequences

- All nodes together write one transaction at a time, and each waits for a
  majority. A slow transaction holds up all nodes.
- `apply` runs on the event loop of raft and must not wait. If a transaction of
  its own node is in the way, it is rolled back, and gets `Conflict`.
- After a timeout it is unknown whether a transaction takes effect. There is an
  error of its own for that, `Uncertain`.
- raft.cr takes a snapshot as one block of memory, on its event loop. SQLite needs
  about 20 ms for 100 MB and 110 ms for 500 MB, without the disk. Streaming would have
  to come from raft.cr.
- The recursive triggers of SQLite are on, as `INSERT OR REPLACE` damages a search
  index otherwise.
- The nodes need raft.cr 0.5, for requests to the leader.
