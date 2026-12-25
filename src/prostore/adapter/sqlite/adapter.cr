require "db"
require "sqlite3"
require "../base"
require "./types"
require "./ddl"
require "./introspect"
require "./search"
require "../../schema/json_path"

module Prostore
  module Adapter
    module SQLite
      # The SQLite implementation of `Prostore::Adapter::Base`.
      class Adapter < Prostore::Adapter::Base
        # Pragma names whose values may be extracted from the connection URL
        # query string and applied per-connection via session_setup.
        PRAGMA_KEYS = %w[journal_mode synchronous cache_size temp_store]

        def initialize(@db : DB::Database, @pragmas : Hash(String, String) = {} of String => String)
          super(@db)
        end

        def quote_ident(name : String) : String
          DDL.quote_ident(name)
        end

        def quote_string(s : String) : String
          DDL.quote_string(s)
        end

        def render_create_table(definition : Schema::Definition) : String
          render_create_table(definition, build_pk_lookup_for(definition))
        end

        def render_create_table(definition : Schema::Definition,
                                pk_lookup : Hash(String, Array(String))) : String
          DDL.render_create_table(definition, pk_lookup)
        end

        def render_create_index(table : String, index : Schema::Index) : String
          DDL.render_create_index(table, index)
        end

        def create_index(executor : Executor, table : String, index : Schema::Index) : Nil
          index.search? ? Search.create(executor, table, index) : super
        end

        def drop_index(executor : Executor, index : Schema::Index) : Nil
          index.search? ? Search.drop(executor, index.name) : super
        end

        # A joined subquery, so the FTS column names cannot clash with the model's.
        def render_search(table : String, search : Query::AST::Search,
                          args : Array(::DB::Any), next_placeholder : -> String) : SearchSQL
          match = search.terms.join(" AND ") do |term|
            %("#{term.text.gsub(%("), %(""))}") + (term.prefix ? "*" : "")
          end
          args << match
          fts = quote_ident(search.index.name)
          pk = "#{quote_ident(table)}.#{quote_ident(search.primary_key)}"
          SearchSQL.new(
            join: " INNER JOIN (SELECT rowid AS prostore_rowid, rank AS prostore_rank FROM #{fts} " \
                  "WHERE #{fts} MATCH #{next_placeholder.call}) AS prostore_search " \
                  "ON prostore_search.prostore_rowid = #{pk}",
            order: "prostore_search.prostore_rank ASC, #{pk} ASC",
          )
        end

        def render_json_eq(column : String, path : Array(String), value : Query::AST::JsonEq::Value,
                           args : Array(::DB::Any), next_placeholder : -> String) : String
          target = DDL.json_value(column, path)
          return "#{target} IS NULL" if value.nil?
          args << value
          "#{target} = #{next_placeholder.call}"
        end

        # `BEGIN IMMEDIATE` takes the write lock at once. A plain `BEGIN` takes it
        # with the first write, after another process may have planned as well.
        def exclusive_transaction(conn : DB::Connection, & : DB::Connection -> T) : T forall T
          exec_control(conn, "BEGIN IMMEDIATE")
          begin
            result = yield conn
            exec_control(conn, "COMMIT")
            result
          rescue ex
            begin
              exec_control(conn, "ROLLBACK")
            rescue
              # SQLite already rolled back; report the original error.
            end
            raise ex
          end
        end

        # A deferred transaction that has read something cannot wait for the write
        # lock: SQLite reports "database is locked" at once, whatever the
        # `busy_timeout`. So take the lock at the start.
        def write_transaction(conn : DB::Connection, & : DB::Connection -> _) : Nil
          exclusive_transaction(conn) do |executor|
            yield executor
            nil
          end
        end

        # crystal-db has already run `BEGIN`, so start again with the lock. If that
        # fails, leave a transaction that crystal-db can roll back.
        def lock_for_writing(conn : DB::Connection) : Nil
          exec_control(conn, "COMMIT")
          begin
            exec_control(conn, "BEGIN IMMEDIATE")
          rescue ex
            exec_control(conn, "BEGIN")
            raise ex
          end
        end

        protected def discard_transaction(conn : DB::Connection) : Nil
          forget_error(conn, "COMMIT")
          exec_control(conn, "ROLLBACK")
        rescue SQLite3::Exception
          # SQLite had already rolled back
        end

        # The driver keeps every statement, and would raise the error of a failed
        # one (such as "database is locked") again when the connection is closed.
        # Resetting the statement clears it.
        private def exec_control(conn : DB::Connection, sql : String) : Nil
          conn.exec(sql)
        rescue ex
          forget_error(conn, sql)
          raise ex
        end

        private def forget_error(conn : DB::Connection, sql : String) : Nil
          return unless conn.is_a?(SQLite3::Connection) && conn.prepared_statements_cache?
          statement = conn.fetch_or_build_prepared_statement(sql)
          LibSQLite3.reset(statement) if statement.is_a?(SQLite3::Statement)
        end

        def column_type(portable : String) : String
          SQLite.affinity(portable)
        end

        def introspect_table_names(executor : Executor = @db) : Array(String)
          Introspect.table_names(executor)
        end

        def introspect_table(name : String, executor : Executor = @db) : LiveTable
          Introspect.table(executor, name)
        end

        def session_setup(conn : DB::Connection) : Nil
          conn.exec "PRAGMA foreign_keys = ON"
          @pragmas.each do |key, value|
            conn.exec "PRAGMA #{key} = #{value}"
          end
        end

        def bookkeeping_id_column_def : String
          "INTEGER PRIMARY KEY AUTOINCREMENT"
        end

        # The id comes from the `ExecResult`: a separate `last_insert_rowid()`
        # query could run on another pooled connection.
        def insert_returning_id(executor : Executor, sql : String, *args) : Int64
          executor.exec(sql, *args).last_insert_id
        end

        def insert_returning_id(executor : Executor, sql : String, args : Array, id_column : String = "id") : Int64
          executor.exec(sql, args: args).last_insert_id
        end

        # One statement holds the write lock, so its ids are consecutive. Works
        # without RETURNING, which needs SQLite 3.35.
        def insert_returning_ids(executor : Executor, sql : String, args : Array, id_column : String,
                                 count : Int32) : Array(Int64)
          last = executor.exec(sql, args: args).last_insert_id
          ((last - count + 1)..last).to_a
        end

        def placeholder(n : Int32) : String
          "?"
        end

        def row_position : String?
          "rowid"
        end

        def unlimited_clause : String?
          "LIMIT -1"
        end

        def orders_decimals? : Bool
          false
        end

        def like_operator : String
          "LIKE"
        end

        def backup(dest : String) : Nil
          @db.exec("VACUUM INTO '#{dest.gsub("'", "''")}'")
        end

        private def build_pk_lookup_for(definition : Schema::Definition) : Hash(String, Array(String))
          h = {} of String => Array(String)
          if pk = definition.primary_key
            h[definition.table_name] = [pk.name.to_s]
          end
          h
        end
      end
    end
  end
end
