# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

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
