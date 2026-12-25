require "db"
require "../schema"
require "./live_state"
require "../query/ast"

module Prostore
  module Adapter
    # The SQL parts of a full-text search: an optional join, an optional WHERE
    # condition and the ordering by relevance.
    record SearchSQL,
      join : String? = nil,
      condition : String? = nil,
      order : String? = nil

    # Abstract backend adapter (ADR-0007).
    #
    # Implementations: SQLite (`Prostore::Adapter::SQLite::Adapter`) and
    # PostgreSQL (`Prostore::Adapter::Postgres::Adapter`). The adapter
    # exposes a uniform surface that the planner, runner, and drift detector
    # consume; backend-specific operational behaviors (e.g., Postgres
    # `CREATE INDEX CONCURRENTLY`) are hidden behind capability flags and
    # per-step planner branching.
    #
    # Methods that issue SQL accept an `Executor` — anything that responds
    # to `exec` and `query_*`. In practice this is `DB::Database`,
    # `DB::Connection`, or `DB::Transaction`. The runner pins all DDL to a
    # single checked-out connection (see `Prostore::Connection#with_connection`)
    # to avoid pool deadlock when multi-step operations call back into the
    # adapter from inside a transaction.
    abstract class Base
      # An "executor" is anything that responds to `exec` and `query_*`.
      # `DB::Transaction` is intentionally excluded — its `connection` should
      # be unwrapped at the call site (`tx.connection`) and passed in here.
      alias Executor = DB::Database | DB::Connection

      getter db : DB::Database

      def initialize(@db : DB::Database)
      end

      # ----------------------------------------------------------- Quoting

      abstract def quote_ident(name : String) : String
      abstract def quote_string(s : String) : String

      # ----------------------------------------------------------- DDL emission

      abstract def render_create_table(definition : Schema::Definition) : String
      abstract def render_create_index(table : String, index : Schema::Index) : String

      # The SQL column type for a portable type tag, as introspection reports it.
      abstract def column_type(portable : String) : String

      # Create an index of any kind.
      def create_index(executor : Executor, table : String, index : Schema::Index) : Nil
        executor.exec(render_create_index(table, index))
      end

      def drop_index(executor : Executor, index : Schema::Index) : Nil
        executor.exec("DROP INDEX #{quote_ident(index.name)}")
      end

      # ----------------------------------------------------------- Search and JSON queries

      # Render a full-text search (ADR-0018). `search.terms` is not empty.
      def render_search(table : String, search : Query::AST::Search,
                        args : Array(::DB::Any), next_placeholder : -> String) : SearchSQL
        raise Prostore::Error.new("Full-text search is not supported by #{self.class}")
      end

      # Render `Q.json_eq` (ADR-0019). `column` is already quoted.
      def render_json_eq(column : String, path : Array(String), value : Query::AST::JsonEq::Value,
                         args : Array(::DB::Any), next_placeholder : -> String) : String
        raise Prostore::Error.new("JSON queries are not supported by #{self.class}")
      end

      # ----------------------------------------------------------- Introspection

      abstract def introspect_table_names(executor : Executor = @db) : Array(String)
      abstract def introspect_table(name : String, executor : Executor = @db) : LiveTable

      def introspect_all(executor : Executor = @db) : Array(LiveTable)
        introspect_table_names(executor).map { |name| introspect_table(name, executor) }
      end

      # ----------------------------------------------------------- Capability flags

      def supports_concurrent_index? : Bool
        false
      end

      def supports_alter_drop_column? : Bool
        true
      end

      def supports_alter_set_not_null? : Bool
        true
      end

      def supports_add_constraint_not_valid? : Bool
        false
      end

      # Like `DB::Connection#transaction`. But if BEGIN, COMMIT or ROLLBACK fails,
      # crystal-db considers the transaction open forever, and gives the connection
      # back to the pool like that. SQLite then really has it open still, and
      # everything that is written later gets lost.
      #
      # If the block has raised, that error is reported and not the one of ROLLBACK.
      def transaction(conn : DB::Connection, & : DB::Transaction -> T) : T? forall T
        opened = nil.as(DB::Transaction?)
        cause = nil.as(Exception?)
        begin
          conn.transaction do |tx|
            opened = tx
            begin
              yield tx
            rescue ex
              cause = ex unless ex.is_a?(DB::Rollback)
              raise ex
            end
          end
        rescue ex
          if tx = opened
            unless tx.closed?
              discard_transaction(conn)
              tx.close
            end
          else
            conn.release_from_transaction
          end
          raise cause || ex
        end
      end

      # Roll back after COMMIT or ROLLBACK has failed. The database may have done
      # it already.
      protected def discard_transaction(conn : DB::Connection) : Nil
        conn.exec("ROLLBACK")
      rescue
        # The error before this one gets reported
      end

      # Run the block in a transaction that at most one process at a time can
      # hold. The runner plans migrations in it.
      def exclusive_transaction(conn : DB::Connection, & : DB::Connection -> T) : T forall T
        result = nil
        transaction(conn) do |tx|
          lock_exclusively(tx.connection)
          result = yield tx.connection
        end
        result.as(T)
      end

      # Run the block, which writes, in a transaction. The runner uses it for the
      # steps of a migration.
      def write_transaction(conn : DB::Connection, & : DB::Connection -> _) : Nil
        transaction(conn) { |tx| yield tx.connection }
      end

      # Called at the start of a transaction that will write. Databases that lock
      # rows have nothing to do.
      def lock_for_writing(conn : DB::Connection) : Nil
      end

      # Take the lock for `exclusive_transaction`, inside its transaction.
      protected def lock_exclusively(conn : DB::Connection) : Nil
      end

      # Connection-establishment hook. Adapters override to set per-connection
      # session state (SQLite's `PRAGMA foreign_keys = ON`).
      def session_setup(conn : DB::Connection) : Nil
      end

      # ----------------------------------------------------------- Backend-specific bookkeeping

      # Column DDL fragment for an auto-incrementing BIGINT primary key on
      # the bookkeeping tables. SQLite emits `INTEGER PRIMARY KEY AUTOINCREMENT`
      # while Postgres emits `BIGSERIAL PRIMARY KEY` (or identity). Each
      # adapter overrides.
      abstract def bookkeeping_id_column_def : String

      # INSERT a row and return its newly-assigned ID. SQLite uses
      # the `ExecResult`; Postgres uses `RETURNING id`. The adapter
      # encapsulates the difference.
      abstract def insert_returning_id(executor : Executor, sql : String, *args) : Int64

      # Array-args overload for callers that build their argument list
      # dynamically (e.g., the record-layer INSERT helper).
      # `id_column` is the auto-increment column.
      abstract def insert_returning_id(executor : Executor, sql : String, args : Array, id_column : String = "id") : Int64

      # Run an INSERT of `count` rows and return their ids in the order of the
      # rows. Ids are assigned in that order, but RETURNING need not keep it.
      def insert_returning_ids(executor : Executor, sql : String, args : Array, id_column : String,
                               count : Int32) : Array(Int64)
        ids = [] of Int64
        executor.query_each("#{sql} RETURNING #{quote_ident(id_column)}", args: args) do |rs|
          ids << rs.read(Int64 | Int32).to_i64
        end
        ids.sort!
      end

      # The n-th positional parameter placeholder in the adapter's SQL
      # syntax. SQLite uses `?` (position-implicit). PostgreSQL uses
      # `$1, $2, …` (position-explicit). crystal-db does NOT translate
      # between them, so SQL strings shared by both adapters must build
      # placeholders via this method.
      abstract def placeholder(n : Int32) : String

      # Convenience: comma-joined sequence of `count` placeholders, e.g.
      # "?, ?, ?" on SQLite or "$1, $2, $3" on Postgres.
      def placeholders(count : Int32) : String
        (1..count).map { |name| placeholder(name) }.join(", ")
      end

      # The operator for a case-insensitive substring match in a WHERE
      # clause.  SQLite's `LIKE` is case-insensitive for ASCII by default;
      # PostgreSQL exposes `ILIKE` for the same purpose.
      abstract def like_operator : String

      # A column that orders the rows of a table without a primary key, if there
      # is one.
      def row_position : String?
      end

      # What to write for OFFSET without LIMIT, if the database needs a LIMIT.
      def unlimited_clause : String?
      end

      # Whether `<` and `>` compare decimal columns by value.
      def orders_decimals? : Bool
        true
      end

      # Write a point-in-time backup to `dest` (an absolute file path).
      # SQLite uses `VACUUM INTO`; PostgreSQL shells out to `pg_dump`.
      abstract def backup(dest : String) : Nil
    end
  end
end
