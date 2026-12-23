require "db"
require "pg"
require "uri"
require "../base"
require "./types"
require "./ddl"
require "./introspect"

module Prostore
  module Adapter
    module Postgres
      # PostgreSQL adapter (ADR-0007).
      #
      # Mirrors `Adapter::SQLite::Adapter` but emits Postgres-idiomatic DDL
      # and supports native ALTER TABLE extensions that SQLite lacks
      # (ALTER COLUMN SET NOT NULL, ALTER TABLE ADD CONSTRAINT FOREIGN KEY,
      # CREATE INDEX CONCURRENTLY).
      #
      # Capability flags below tell the planner which operations the adapter
      # can do natively. ApplyNotNull and AddForeignKey/DropForeignKey honor
      # these and avoid the SQLite table-rebuild dance.
      class Adapter < Prostore::Adapter::Base
        def initialize(@db : DB::Database, @url : String)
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

        def render_search(table : String, search : Query::AST::Search,
                          args : Array(::DB::Any), next_placeholder : -> String) : SearchSQL
          config = DDL.search_config(search.index)
          query = search.terms.join(" && ") do |term|
            if term.prefix
              # A quoted lexeme with ' and \ doubled; the text is never syntax.
              args << "'#{term.text.gsub('\\', "\\\\").gsub("'", "''")}':*"
              "to_tsquery(#{config}, #{next_placeholder.call})"
            else
              args << term.text
              "phraseto_tsquery(#{config}, #{next_placeholder.call})"
            end
          end
          vector = DDL.search_vector(search.index, table)
          # `$n` can be repeated, so the ordering reuses the same arguments.
          SearchSQL.new(
            condition: "#{vector} @@ (#{query})",
            order: "ts_rank(#{vector}, #{query}) DESC, " \
                   "#{quote_ident(table)}.#{quote_ident(search.primary_key)} ASC",
          )
        end

        # Compared as JSONB, so numbers, strings and booleans keep their type.
        def render_json_eq(column : String, path : Array(String), value : Query::AST::JsonEq::Value,
                           args : Array(::DB::Any), next_placeholder : -> String) : String
          return "(#{column} #>> #{Schema::JSONPath.postgres(path)}) IS NULL" if value.nil?
          args << value.to_json
          "(#{DDL.json_value(column, path)}) = #{next_placeholder.call}::jsonb"
        end

        # Any constant works; all prostore processes must use the same one.
        MIGRATION_LOCK_KEY = 7_021_776_511_i64

        # Released when the transaction ends.
        protected def lock_exclusively(conn : DB::Connection) : Nil
          conn.exec("SELECT pg_advisory_xact_lock(#{MIGRATION_LOCK_KEY})")
        end

        def column_type(portable : String) : String
          Postgres.column_type(portable)
        end

        def introspect_table_names(executor : Executor = @db) : Array(String)
          Introspect.table_names(executor)
        end

        def introspect_table(name : String, executor : Executor = @db) : LiveTable
          Introspect.table(executor, name)
        end

        # Postgres supports native ALTER COLUMN SET NOT NULL.
        def supports_alter_set_not_null? : Bool
          true
        end

        # CREATE INDEX CONCURRENTLY runs outside a transaction and avoids
        # holding an exclusive lock — required for online index creation
        # against large production tables. The Steps executor consults this
        # flag to skip the transaction wrapper and route through the
        # recovery-aware concurrent path.
        def supports_concurrent_index? : Bool
          true
        end

        # Postgres supports ADD CONSTRAINT NOT VALID + VALIDATE CONSTRAINT
        # for online FK addition. Same caveat as concurrent_index — the
        # planner can adopt this in a future revision.
        def supports_add_constraint_not_valid? : Bool
          true
        end

        # No per-connection session setup required for Postgres beyond
        # what crystal-pg sets up (utf8 client encoding, etc.).
        def session_setup(conn : DB::Connection) : Nil
        end

        def bookkeeping_id_column_def : String
          "BIGSERIAL PRIMARY KEY"
        end

        def insert_returning_id(executor : Executor, sql : String, *args) : Int64
          executor.scalar(sql + " RETURNING id", *args).as(Int64)
        end

        def insert_returning_id(executor : Executor, sql : String, args : Array, id_column : String = "id") : Int64
          executor.scalar("#{sql} RETURNING #{quote_ident(id_column)}", args: args).as(Int64 | Int32).to_i64
        end

        def row_position : String?
          "ctid"
        end

        def placeholder(n : Int32) : String
          "$#{n}"
        end

        def like_operator : String
          "ILIKE"
        end

        # URL options that both crystal-pg and libpq know, with the environment
        # variable libpq reads them from.
        private PG_DUMP_ENV = {
          "sslmode"          => "PGSSLMODE",
          "sslcert"          => "PGSSLCERT",
          "sslkey"           => "PGSSLKEY",
          "sslrootcert"      => "PGSSLROOTCERT",
          "application_name" => "PGAPPNAME",
        }

        def backup(dest : String) : Nil
          uri = URI.parse(@url)
          params = URI::Params.parse(uri.query || "")
          args = ["-Fp", "-f", dest]
          if host = uri.hostname.presence || params["host"]?
            args += ["-h", host]
          end
          if port = uri.port || params["port"]?
            args += ["-p", port.to_s]
          end
          if user = uri.user
            args += ["-U", user]
          end
          db_name = uri.path.lstrip('/')
          args << db_name unless db_name.empty?

          # The password is not an argument, because other users could see it.
          # Without one, pg_dump looks in PGPASSWORD and .pgpass itself.
          env = {} of String => String
          if password = uri.password
            env["PGPASSWORD"] = password
          end
          PG_DUMP_ENV.each do |option, variable|
            if value = params[option]?
              env[variable] = value
            end
          end
          stderr = IO::Memory.new
          result = Process.run("pg_dump", args: args, env: env,
            input: Process::Redirect::Close,
            output: Process::Redirect::Close,
            error: stderr)
          raise Prostore::Error.new("pg_dump failed (exit #{result.exit_code}): #{stderr}") unless result.success?
        end

        private def build_pk_lookup_for(definition : Schema::Definition) : Hash(String, Array(String))
          h = {} of String => Array(String)
          if pk = definition.primary_key
            h[definition.table_name] = [pk.name]
          end
          h
        end
      end
    end
  end
end
