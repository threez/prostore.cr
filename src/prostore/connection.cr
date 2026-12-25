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
  # `Connection` delegates `exec`, `scalar`, `query_one`, `query_one?` and
  # `query_each` to the pool or, inside `transaction`, to the connection of the
  # transaction (ADR-0020). `db` is always the pool.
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

    # The transactions a fiber has open, outermost first, and their connection.
    private class Scope
      getter connection : DB::Connection
      getter transactions = [] of DB::Transaction

      # What to do after the commit, for each open transaction.
      getter commit_hooks = [] of Array(-> Nil)

      # Whether the outermost open transaction was started with `immediate`.
      property? immediate = false

      def initialize(@connection : DB::Connection)
      end

      # The innermost open transaction. The block may have closed some with
      # `tx.commit` or `tx.rollback`.
      def current? : DB::Transaction?
        @transactions.reverse_each.find { |transaction| !transaction.closed? }
      end
    end

    @scopes = {} of Fiber => Scope
    @scopes_lock = Mutex.new

    def initialize(@db : DB::Database, @adapter : Adapter::Base, @url : String)
    end

    # Where statements of the current fiber run: the connection of its
    # transaction, or the pool.
    def executor : Adapter::Base::Executor
      scope?.try(&.connection) || @db
    end

    # Whether the current fiber is inside a `transaction` block.
    def in_transaction? : Bool
      !scope?.nil?
    end

    private def scope? : Scope?
      @scopes_lock.synchronize { @scopes[Fiber.current]? }
    end

    def close : Nil
      @db.close
    end

    # Acquire a single connection and yield it. The runner uses this to keep
    # all bootstrap / migration DDL on one connection so that nested
    # operations don't deadlock the pool. Inside `transaction` it is the
    # connection of the transaction.
    def with_connection(&)
      if scope = scope?
        return yield scope.connection
      end
      @db.using_connection do |conn|
        yield conn
      end
    end

    # Convenience delegates so callers can use conn.exec / conn.scalar etc.
    # without reaching into conn.db directly.

    def exec(query : String, *args_, args : Array? = nil) : DB::ExecResult
      executor.exec(query, *args_, args: args)
    end

    def scalar(query : String, *args_, args : Array? = nil)
      executor.scalar(query, *args_, args: args)
    end

    def query_one(query : String, *args_, args : Array? = nil, & : DB::ResultSet -> T) forall T
      executor.query_one(query, *args_, args: args) { |rs| yield rs }
    end

    def query_one?(query : String, *args_, args : Array? = nil, & : DB::ResultSet -> T) forall T
      executor.query_one?(query, *args_, args: args) { |rs| yield rs }
    end

    def query_each(query : String, *args_, args : Array? = nil, & : DB::ResultSet -> Nil) : Nil
      executor.query_each(query, *args_, args: args) { |rs| yield rs }
    end

    # Run the block in a transaction. Everything the current fiber does through
    # this connection takes part, including `save`, `destroy` and queries of
    # models if this is `Prostore.default_connection` (ADR-0020).
    #
    # An exception rolls back and is raised again, except `DB::Rollback`. A
    # nested call is a savepoint, so it can be rolled back on its own.
    #
    # Use `immediate` if the block reads before it writes and other connections
    # write to the same SQLite database. It waits for the write lock at the
    # start. Without it, the first write fails with "database is locked" if
    # another one is writing, whatever the `busy_timeout`. It has no effect on
    # PostgreSQL.
    def transaction(immediate : Bool = false, & : DB::Transaction -> T) : T? forall T
      if scope = scope?
        return run_transaction(scope, immediate) { |tx| yield tx }
      end

      @db.using_connection do |connection|
        scope = Scope.new(connection)
        @scopes_lock.synchronize { @scopes[Fiber.current] = scope }
        begin
          run_transaction(scope, immediate) { |tx| yield tx }
        ensure
          @scopes_lock.synchronize { @scopes.delete(Fiber.current) }
        end
      end
    end

    # :nodoc:
    # Call the block once the changes of the current fiber are committed. It is
    # not called if they are rolled back, nor if the transaction block ends it
    # itself with `tx.commit` or `break`.
    def on_commit(&block : -> Nil) : Nil
      if hooks = scope?.try(&.commit_hooks.last?)
        hooks << block
      else
        block.call
      end
    end

    private def run_transaction(scope : Scope, immediate : Bool, & : DB::Transaction -> T) : T? forall T
      outer_transaction = scope.current?
      if outer_transaction.nil?
        scope.immediate = immediate
      elsif immediate && !scope.immediate?
        raise Prostore::Error.new(
          "A nested transaction cannot be immediate: the lock is taken when the outermost one starts. " \
          "Pass `immediate: true` there.")
      end

      hooks = [] of -> Nil
      completed = false
      scope.commit_hooks << hooks

      result = begin
        if outer_transaction
          outer_transaction.transaction do |tx|
            value = enter_transaction(scope, tx) { yield tx }
            completed = !tx.closed?
            value
          end
        else
          @adapter.transaction(scope.connection) do |tx|
            @adapter.lock_for_writing(tx.connection) if immediate
            value = enter_transaction(scope, tx) { yield tx }
            completed = !tx.closed?
            value
          end
        end
      ensure
        scope.commit_hooks.pop
      end

      if completed
        # A savepoint is committed together with the transaction around it.
        outer = scope.commit_hooks.last?
        outer ? outer.concat(hooks) : hooks.each(&.call)
      end
      result
    end

    private def enter_transaction(scope : Scope, tx : DB::Transaction, & : -> T) : T forall T
      scope.transactions << tx
      begin
        yield
      ensure
        scope.transactions.pop
      end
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
