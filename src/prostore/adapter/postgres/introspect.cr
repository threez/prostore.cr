require "db"
require "../live_state"
require "../base"

module Prostore
  module Adapter
    module Postgres
      # PostgreSQL introspection via information_schema and pg_catalog
      # (ADR-0010 drift detection backbone).
      #
      # Everything is looked up in `current_schema()`, the schema in which
      # `CREATE TABLE` without a schema name creates tables. Names are compared
      # as they are, so mixed-case names work.
      module Introspect
        extend self

        # Selects the oid of the table $1.
        private TABLE_OID = <<-SQL
          (SELECT c.oid FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
           WHERE c.relname = $1 AND n.nspname = current_schema() AND c.relkind IN ('r', 'p'))
          SQL

        def table_names(executor : Prostore::Adapter::Base::Executor) : Array(String)
          out = [] of String
          executor.query_each(
            "SELECT tablename FROM pg_tables WHERE schemaname = current_schema() ORDER BY tablename"
          ) do |rs|
            out << rs.read(String)
          end
          out
        end

        def columns(executor : Prostore::Adapter::Base::Executor, table : String) : Array(LiveColumn)
          rows = [] of NamedTuple(name: String, data_type: String, is_nullable: String, column_default: String?, is_identity: String)
          executor.query_each(<<-SQL, table) do |rs|
            SELECT column_name, data_type, is_nullable, column_default, is_identity
            FROM information_schema.columns
            WHERE table_schema = current_schema() AND table_name = $1
            ORDER BY ordinal_position
            SQL
            rows << {
              name:           rs.read(String),
              data_type:      rs.read(String),
              is_nullable:    rs.read(String),
              column_default: rs.read(String?),
              is_identity:    rs.read(String),
            }
          end

          # Resolve primary-key columns separately.
          pk_set = Set(String).new
          executor.query_each(<<-SQL, table) do |rs|
            SELECT a.attname
            FROM pg_index i
            JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = ANY(i.indkey)
            WHERE i.indrelid = #{TABLE_OID} AND i.indisprimary
            SQL
            pk_set << rs.read(String)
          end

          rows.map do |row|
            LiveColumn.new(
              name: row[:name],
              type_text: row[:data_type],
              nullable: row[:is_nullable] == "YES",
              default_text: row[:column_default],
              primary: pk_set.includes?(row[:name]),
              auto_increment: row[:is_identity] == "YES",
            )
          end
        end

        def indexes(executor : Prostore::Adapter::Base::Executor, table : String) : Array(LiveIndex)
          out = [] of LiveIndex
          executor.query_each(<<-SQL, table) do |rs|
            SELECT i.relname AS index_name, ix.indisunique,
                   (SELECT string_agg(COALESCE(a.attname::text, '#{LiveIndex::EXPRESSION}'), ',' ORDER BY key.position)
                    FROM unnest(ix.indkey) WITH ORDINALITY AS key(attnum, position)
                    LEFT JOIN pg_attribute a ON a.attrelid = t.oid AND a.attnum = key.attnum) AS cols,
                   pg_get_expr(ix.indpred, ix.indrelid) AS predicate,
                   am.amname = 'btree' AND ix.indisvalid AND ix.indexprs IS NULL
                     AND ix.indnkeyatts = ix.indnatts AND NOT (0 <> ANY(ix.indoption))
                     AND NOT EXISTS (SELECT 1 FROM pg_opclass o
                                     WHERE o.oid = ANY(ix.indclass) AND NOT o.opcdefault) AS plain
            FROM pg_class t
            JOIN pg_index ix ON ix.indrelid = t.oid
            JOIN pg_class i ON i.oid = ix.indexrelid
            JOIN pg_am am ON am.oid = i.relam
            WHERE t.oid = #{TABLE_OID} AND NOT ix.indisprimary
            SQL
            name = rs.read(String)
            uniq = rs.read(Bool)
            cols_str = rs.read(String)
            predicate = rs.read(String?)
            plain = rs.read(Bool)

            cols = cols_str.split(',').reject(&.empty?)
            out << LiveIndex.new(
              name: name, columns: cols, unique: uniq, where_sql: predicate, plain: plain,
            )
          end
          out
        end

        def foreign_keys(executor : Prostore::Adapter::Base::Executor, table : String) : Array(LiveForeignKey)
          out = [] of LiveForeignKey
          current = nil
          # One row per column pair, in the order of the declaration.
          executor.query_each(<<-SQL, table) do |rs|
            SELECT con.conname, src.attname, ref.relname, tgt.attname,
                   con.confdeltype::text, con.confupdtype::text
            FROM pg_constraint con
            JOIN pg_class ref ON ref.oid = con.confrelid
            CROSS JOIN LATERAL unnest(con.conkey, con.confkey) WITH ORDINALITY AS pair(src, tgt, position)
            JOIN pg_attribute src ON src.attrelid = con.conrelid AND src.attnum = pair.src
            JOIN pg_attribute tgt ON tgt.attrelid = con.confrelid AND tgt.attnum = pair.tgt
            WHERE con.contype = 'f' AND con.conrelid = #{TABLE_OID}
            ORDER BY con.conname, pair.position
            SQL
            name = rs.read(String)
            source = rs.read(String)
            ref_table = rs.read(String)
            target = rs.read(String)
            on_delete = parse_action(rs.read(String))
            on_update = parse_action(rs.read(String))

            if current.nil? || current.name != name
              current = LiveForeignKey.new(
                name: name,
                columns: [] of String,
                references_table: ref_table,
                references_columns: [] of String,
                on_delete: on_delete,
                on_update: on_update,
              )
              out << current
            end
            current.columns << source
            current.references_columns << target
          end
          out
        end

        # Whether `table` has a constraint with this name. Other tables may have
        # one as well.
        def constraint?(executor : Prostore::Adapter::Base::Executor, table : String, name : String) : Bool
          executor.scalar(
            "SELECT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = #{TABLE_OID} AND conname = $2::text::name)",
            table, name).as(Bool)
        end

        # The CHECK constraints prostore created for an enum column. The name
        # contains the name the column had at that time (ADR-0016).
        def enum_checks(executor : Prostore::Adapter::Base::Executor, table : String, column : String) : Array(String)
          names = [] of String
          executor.query_each(<<-SQL, table, column) do |rs|
            SELECT con.conname FROM pg_constraint con
            JOIN pg_attribute a ON a.attrelid = con.conrelid AND con.conkey = ARRAY[a.attnum]
            WHERE con.conrelid = #{TABLE_OID} AND con.contype = 'c' AND a.attname = $2
            ORDER BY con.conname
            SQL
            names << rs.read(String)
          end
          names.select do |name|
            name.ends_with?("_enum_chk") || Schema::Identifier.cut?("#{table}_#{column}_enum_chk", name)
          end
        end

        # Whether a failed CREATE INDEX CONCURRENTLY left this index behind.
        def invalid_index?(executor : Prostore::Adapter::Base::Executor, name : String) : Bool
          executor.scalar(<<-SQL, name).as(Bool)
            SELECT EXISTS (
              SELECT 1 FROM pg_index i
              JOIN pg_class c ON c.oid = i.indexrelid
              JOIN pg_namespace n ON n.oid = c.relnamespace
              WHERE c.relname = $1::text::name AND n.nspname = current_schema() AND NOT i.indisvalid
            )
            SQL
        end

        def table(executor : Prostore::Adapter::Base::Executor, name : String) : LiveTable
          LiveTable.new(
            name: name,
            columns: columns(executor, name),
            indexes: indexes(executor, name),
            foreign_keys: foreign_keys(executor, name),
          )
        end

        # The action codes of pg_constraint.
        private def parse_action(code : String) : Symbol
          case code
          when "r" then :restrict
          when "c" then :cascade
          when "n" then :set_null
          when "d" then :set_default
          else          :no_action
          end
        end
      end
    end
  end
end
