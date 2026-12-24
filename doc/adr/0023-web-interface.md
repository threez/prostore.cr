# ADR-0023: Web interface

## Status

Accepted (2026-12-24).

## Context

`prostore browse` needs a terminal on a machine that reaches the database. For
an application on a server, a page in the application is easier to get to, and
following references suits a browser better.

Applications that do not use it must not pay for it. Those that do should not
need Node, a directory of assets or access to other hosts.

## Decision

`require "prostore/web"` adds `Prostore::Web`. `require "prostore"` alone does
not load it.

- The frontend is a Vue application in `web/`. Vite builds it to one HTML file,
  `src/prostore/web/index.html`, which is committed and compiled into the
  binary. CI fails if the file does not match its sources.
- Routes are in the hash, so the server needs one page and works below any path.
  The trail of visited records is kept in the state of the browser history. The
  back button, the trail and a reload therefore always agree.
- It is an `HTTP::Handler`, so it fits into an existing server. `Web.serve` is a
  server of its own.
- `password:` has to be given. `nil` turns the login off; `Web.serve` then
  accepts only requests from and to this computer.
- Sessions are kept in memory. A table for them would be a change to the schema
  of the application.
- Changes need a custom header, which other sites cannot send, in addition to a
  `SameSite=Strict` cookie. The content security policy allows only the code of
  the page itself.
- The terminal and the web interface share `Prostore::Browse`, which reads and
  writes rows and converts the entered text to the type of the column.
- A backup is created by one request and fetched by another, so that the page can
  show errors. It waits in a directory that only the user of the process can
  read, for ten minutes at most.
- Restoring a backup, running migrations and free SQL are left out. They can
  destroy more than one row, and there are no roles to limit them to.
- The tables of prostore itself are read-only. A wrong value there can break
  the next migration.

## Consequences

- A restart logs everybody out. Several processes behind a load balancer need
  sticky sessions.
- There is one password and no roles. Whoever has it can change every row, past
  any checks in the application.
- Changing the page needs Node; using or releasing the shard does not.
- The built file is part of each diff that changes the page.
