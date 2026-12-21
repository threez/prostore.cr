require "db"
require "uri"
require "http/params"
require "./adapter/sqlite/adapter"
require "./adapter/sqlite/service_adapter"
require "./adapter/postgres/adapter"

module Prostore
  # High-level handle bundling a `DB::Database` pool with a chosen `Adapter`.
  #
  # Per-connection session setup (e.g. `PRAGMA foreign_keys = ON` for
  # SQLite, ADR-0012) is installed via `DB::Database#setup_connection` so
  # every connection acquired from the pool is initialized.
  #
  # `Connection` delegates `exec`, `scalar`, `query_one`, `query_one?`,
  # `query_each`, and `transaction` directly to the underlying pool, so
  # callers can use `conn.exec(...)` rather than `conn.db.exec(...)`.
  class Connection
    getter db : DB::Database
    getter adapter : Adapter::Base
    getter url : String

    # *adapter* names the SQL dialect explicitly, for a URL whose scheme is not
    # `sqlite3:`/`postgres:` (a custom crystal-db driver): `:sqlite`,
    # `:sqlite_service` (SQLite behind the freebsd.cr service, see the README)
    # or `:postgres`. By default it follows the URL scheme.
    def self.open(url : String, adapter name : Symbol? = nil) : Connection
      url = absolute_sqlite_url(url)
      db = DB.open(url)
      adapter = name ? explicit_adapter(db, url, name) : create_adapter(db, url)
      db.setup_connection { |conn| adapter.session_setup(conn) }
      new(db, adapter, url)
    end

    def initialize(@db : DB::Database, @adapter : Adapter::Base, @url : String)
    end

    def close : Nil
      @db.close
    end

    # Acquire a single connection and yield it. The runner uses this to keep
    # all bootstrap / migration DDL on one connection so that nested
    # operations don't deadlock the pool.
    def with_connection(&)
      @db.using_connection do |conn|
        yield conn
      end
    end

    # Convenience delegates so callers can use conn.exec / conn.scalar etc.
    # without reaching into conn.db directly.

    def exec(query : String, *args_, args : Array? = nil) : DB::ExecResult
      @db.exec(query, *args_, args: args)
    end

    def scalar(query : String, *args_, args : Array? = nil)
      @db.scalar(query, *args_, args: args)
    end

    def query_one(query : String, *args_, args : Array? = nil, & : DB::ResultSet -> T) forall T
      @db.query_one(query, *args_, args: args) { |rs| yield rs }
    end

    def query_one?(query : String, *args_, args : Array? = nil, & : DB::ResultSet -> T) forall T
      @db.query_one?(query, *args_, args: args) { |rs| yield rs }
    end

    def query_each(query : String, *args_, args : Array? = nil, & : DB::ResultSet -> Nil) : Nil
      @db.query_each(query, *args_, args: args) { |rs| yield rs }
    end

    def transaction(& : DB::Transaction -> T) forall T
      @db.transaction { |tx| yield tx }
    end

    # A SQLite URL whose file path is relative (`sqlite3://app.db`), with the
    # path made absolute against the current directory; every other URL is
    # returned unchanged (absolute paths, `:memory:`, PostgreSQL).
    #
    # The pool opens connections lazily, long after `open` returns. A relative
    # name is resolved by SQLite with `getcwd(2)` on every one of them, and
    # that fails when the process has entered a Capsicum sandbox in between
    # (`cap_enter`): the first connection worked, the one the pool opens under
    # load does not. Resolving the path once, here, makes both work. A process
    # that is already in capability mode must pass an absolute path.
    def self.absolute_sqlite_url(url : String) : String
      return url unless url.starts_with?("sqlite3:")
      uri = URI.parse(url)
      return url if uri.opaque?
      name = URI.decode_www_form((uri.hostname || "") + uri.path)
      return url if name.empty? || name.starts_with?('/') || name.starts_with?(':') || name.starts_with?("file:")
      absolute = begin
        File.expand_path(name)
      rescue ex : File::Error
        raise Prostore::Error.new(
          "SQLite path `#{name}` is relative and the current directory is not available (capability mode?): " \
          "use an absolute path, e.g. sqlite3:///var/db/app.db (#{ex.message})")
      end
      rebuilt = "sqlite3://" + URI.encode_path(absolute).gsub("+", "%2B")
      rebuilt += "?#{uri.query}" if uri.query
      rebuilt
    end

    private def self.explicit_adapter(db : DB::Database, url : String, name : Symbol) : Adapter::Base
      case name
      when :sqlite         then Adapter::SQLite::Adapter.new(db, extract_sqlite_pragmas(url))
      when :sqlite_service then Adapter::SQLite::ServiceAdapter.new(db)
      when :postgres       then Adapter::Postgres::Adapter.new(db, url)
      else
        db.close
        raise Prostore::Error.new("Unknown adapter #{name.inspect} (use :sqlite, :sqlite_service or :postgres)")
      end
    end

    private def self.create_adapter(db : DB::Database, url : String) : Adapter::Base
      case url
      when .starts_with?("sqlite3:")
        Adapter::SQLite::Adapter.new(db, extract_sqlite_pragmas(url))
      when .starts_with?("postgres:"), .starts_with?("postgresql:")
        Adapter::Postgres::Adapter.new(db, url)
      else
        raise Prostore::Error.new("Unsupported database URL: #{url} (supported schemes: sqlite3:, postgres:)")
      end
    end

    private def self.extract_sqlite_pragmas(url : String) : Hash(String, String)
      pragmas = {} of String => String
      query = URI.parse(url).query
      return pragmas unless query
      HTTP::Params.parse(query).each do |key, value|
        pragmas[key] = value if Adapter::SQLite::Adapter::PRAGMA_KEYS.includes?(key)
      end
      pragmas
    end
  end
end
