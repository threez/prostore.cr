require "db"
require "../adapter/base"
require "../adapter/sqlite/adapter"
require "../adapter/sqlite/ddl"
require "../adapter/sqlite/rebuild"
require "../adapter/postgres/adapter"
require "../adapter/postgres/ddl"
require "../drift/schema_table"
require "./step"

module Prostore
  module Steps
    # Executes a single Step against the database, then updates
    # `prostore_schema` to reflect the new state.
    #
    # Each step runs in its own transaction (per `Steps.requires_transaction?`),
    # and `prostore_schema` is updated in the same transaction so the
    # bookkeeping stays consistent with the DDL outcome. Step status,
    # lease heartbeats, and resume are handled by the migration runner.
    module Executor
      extend self

      # The block runs after the step, in the same transaction if it has one. The
      # runner marks the step complete there, so that a crash cannot leave an
      # applied step marked as unfinished.
      def execute(adapter : Prostore::Adapter::Base,
                  conn : DB::Connection,
                  step : Kind::Any,
                  pk_lookup : Hash(String, Array(String)) = {} of String => Array(String),
                  model_lookup : Hash(String, Prostore::Model.class) = {} of String => Prostore::Model.class,
                  & : DB::Connection ->) : Nil
        if !step.is_a?(Kind::CreateTable) && sqlite_rebuild?(step, adapter)
          execute_sqlite_rebuild(adapter, conn, step.table_name) do |executor|
            run(adapter, executor, step, pk_lookup, model_lookup)
            yield executor
          end
        elsif Steps.requires_transaction?(step, adapter)
          adapter.write_transaction(conn) do |executor|
            run(adapter, executor, step, pk_lookup, model_lookup)
            yield executor
          end
        else
          run(adapter, conn, step, pk_lookup, model_lookup)
          yield conn
        end
      end

      def execute(adapter : Prostore::Adapter::Base, conn : DB::Connection, step : Kind::Any) : Nil
        execute(adapter, conn, step) { }
      end

      # Steps that SQLite can only perform by rebuilding the table.
      private def sqlite_rebuild?(step : Kind::Any, adapter : Prostore::Adapter::Base) : Bool
        return false unless adapter.is_a?(Prostore::Adapter::SQLite::Adapter)
        case step
        when Kind::ApplyNotNull, Kind::AddForeignKey, Kind::DropForeignKey, Kind::AlterEnumMembers,
             Kind::AlterDefault
          true
        when Kind::AddColumn
          computed_default?(step.field)
        else
          false
        end
      end

      # Whether the default is not a literal. SQLite does not add such a column to
      # a table with rows.
      private def computed_default?(field : Schema::Field) : Bool
        default = field.default_sql
        !default.nil? && !default.matches?(/\A(?:[+-]?[\d.]+(?:e[+-]?\d+)?|x?'(?:[^']|'')*'|NULL|TRUE|FALSE)\z/i)
      end

      # Run a table rebuild with foreign-key enforcement off, following
      # https://www.sqlite.org/lang_altertable.html#otheralter. With it on, the
      # rebuild's DROP TABLE implicitly deletes every row first, which fires
      # ON DELETE actions (CASCADE, SET NULL) in the referencing tables. The
      # pragma has no effect inside a transaction, so it is set around it.
      private def execute_sqlite_rebuild(adapter : Prostore::Adapter::Base, conn : DB::Connection, table : String, &) : Nil
        enforced = foreign_keys_enforced?(conn)
        conn.exec("PRAGMA foreign_keys = OFF")
        if foreign_keys_enforced?(conn)
          raise Prostore::MigrationError.new(
            "Cannot rebuild `#{table}`: foreign-key enforcement cannot be " \
            "turned off, because the connection is already inside a transaction."
          )
        end
        begin
          adapter.write_transaction(conn) do |executor|
            yield executor
            check_foreign_keys(executor, table)
          end
        ensure
          conn.exec("PRAGMA foreign_keys = ON") if enforced
        end
      end

      private def foreign_keys_enforced?(conn : DB::Connection) : Bool
        conn.scalar("PRAGMA foreign_keys").as(Int64) == 1
      end

      # The copied rows were not checked while enforcement was off.
      private def check_foreign_keys(conn : DB::Connection, table : String) : Nil
        violations = conn.scalar("SELECT COUNT(*) FROM pragma_foreign_key_check(?)", table).as(Int64)
        return if violations == 0
        raise Prostore::MigrationError.new(
          "Rebuilding `#{table}` leaves #{violations} foreign-key violation(s): rows reference " \
          "missing parent rows. Fix the data and run the migration again."
        )
      end

      private def run(adapter : Prostore::Adapter::Base,
                      executor : Prostore::Adapter::Base::Executor,
                      step : Kind::Any,
                      pk_lookup : Hash(String, Array(String)),
                      model_lookup : Hash(String, Prostore::Model.class)) : Nil
        case step
        when Kind::CreateTable
          run_create_table(adapter, executor, step, pk_lookup)
        when Kind::DropTable
          run_drop_table(adapter, executor, step)
        when Kind::AddColumn
          run_add_column(adapter, executor, step)
        when Kind::DropColumn
          run_drop_column(adapter, executor, step)
        when Kind::RenameColumn
          run_rename_column(adapter, executor, step)
        when Kind::AddIndex
          run_add_index(adapter, executor, step)
        when Kind::DropIndex
          run_drop_index(adapter, executor, step)
        when Kind::RenameIndex
          run_rename_index(adapter, executor, step)
        when Kind::AddColumnNullable
          run_add_column_nullable(adapter, executor, step)
        when Kind::BackfillSqlExpr
          run_backfill_sql_expr(adapter, executor, step)
        when Kind::BackfillCrystalLambda
          run_backfill_crystal_lambda(adapter, executor, step, model_lookup)
        when Kind::ApplyNotNull
          run_apply_not_null(adapter, executor, step)
        when Kind::AddForeignKey
          run_add_foreign_key(adapter, executor, step, pk_lookup)
        when Kind::DropForeignKey
          run_drop_foreign_key(adapter, executor, step)
        when Kind::ResetSequence
          run_reset_sequence(adapter, executor, step)
        when Kind::AlterEnumMembers
          run_alter_enum_members(adapter, executor, step)
        when Kind::AlterDefault
          run_alter_default(adapter, executor, step)
        end
      end

      # ---- ResetSequence (ADR-0013) ----------------------------------------

      private def run_reset_sequence(adapter, executor, step : Kind::ResetSequence) : Nil
        case adapter
        when Prostore::Adapter::SQLite::Adapter
          # SQLite: sqlite_sequence is auto-maintained on AUTOINCREMENT, but
          # explicit-ID inserts above the current seq value don't always
          # update it. Set it explicitly to MAX(col).
          max_value = executor.scalar(
            "SELECT COALESCE(MAX(#{adapter.quote_ident(step.column_name)}), 0) " \
            "FROM #{adapter.quote_ident(step.table_name)}"
          )
          executor.exec(
            "UPDATE sqlite_sequence SET seq = #{adapter.placeholder(1)} " \
            "WHERE name = #{adapter.placeholder(2)}",
            max_value, step.table_name,
          )
        when Prostore::Adapter::Postgres::Adapter
          # Postgres: setval(pg_get_serial_sequence(...), MAX(col)). The
          # COALESCE-with-1 keeps the sequence valid for empty tables.
          executor.exec(
            "SELECT setval(pg_get_serial_sequence(#{adapter.placeholder(1)}, #{adapter.placeholder(2)}), " \
            "(SELECT COALESCE(MAX(#{adapter.quote_ident(step.column_name)}), 1) " \
            "FROM #{adapter.quote_ident(step.table_name)}))",
            # Parsed as an identifier, so it has to be quoted.
            adapter.quote_ident(step.table_name), step.column_name,
          )
        else
          raise Prostore::MigrationError.new("ResetSequence not implemented for adapter #{adapter.class}")
        end
      end

      # ---- per-kind handlers ------------------------------------------------

      private def run_create_table(adapter, executor, step : Kind::CreateTable, pk_lookup) : Nil
        sql = case adapter
              when Prostore::Adapter::SQLite::Adapter
                adapter.render_create_table(step.definition, pk_lookup)
              when Prostore::Adapter::Postgres::Adapter
                adapter.render_create_table(step.definition, pk_lookup)
              else
                adapter.render_create_table(step.definition)
              end
        executor.exec(sql)

        step.definition.indexes.each do |idx|
          adapter.create_index(executor, step.definition.table_name, idx)
        end

        step.definition.fields.each do |field|
          Drift::SchemaTable.upsert_field(adapter, executor, step.definition.table_name, field)
        end
        step.definition.indexes.each do |idx|
          Drift::SchemaTable.upsert_index(adapter, executor, step.definition.table_name, idx)
        end
        step.definition.foreign_keys.each do |fk|
          Drift::SchemaTable.upsert_foreign_key(adapter, executor, step.definition.table_name, fk)
        end
      end

      private def run_drop_table(adapter, executor, step : Kind::DropTable) : Nil
        executor.exec("DROP TABLE #{adapter.quote_ident(step.table_name)}")
        # Remove ALL bookkeeping rows for this table.
        executor.exec(
          "DELETE FROM #{adapter.quote_ident(Migration::Bookkeeping::SCHEMA_TABLE)} " \
          "WHERE table_name = #{adapter.placeholder(1)}",
          step.table_name,
        )
      end

      private def run_add_column(adapter, executor, step : Kind::AddColumn) : Nil
        # An empty table takes the column as is. Prefer that: a rebuild loses
        # constraints that prostore does not manage.
        if adapter.is_a?(Prostore::Adapter::SQLite::Adapter) && computed_default?(step.field) &&
           executor.query_one?("SELECT 1 FROM #{adapter.quote_ident(step.table_name)} LIMIT 1", as: Int64)
          return add_computed_column_sqlite(adapter, executor, step)
        end
        col_def = case adapter
                  when Prostore::Adapter::SQLite::Adapter
                    Prostore::Adapter::SQLite::DDL.render_column(step.field, step.table_name)
                  when Prostore::Adapter::Postgres::Adapter
                    Prostore::Adapter::Postgres::DDL.render_column(step.field, step.table_name)
                  else
                    raise Prostore::MigrationError.new("AddColumn not implemented for adapter #{adapter.class}")
                  end
        executor.exec("ALTER TABLE #{adapter.quote_ident(step.table_name)} ADD COLUMN #{col_def}")
        Drift::SchemaTable.upsert_field(adapter, executor, step.table_name, step.field)
      end

      private def run_drop_column(adapter, executor, step : Kind::DropColumn) : Nil
        executor.exec(
          "ALTER TABLE #{adapter.quote_ident(step.table_name)} " \
          "DROP COLUMN #{adapter.quote_ident(step.column_name)}"
        )
        Drift::SchemaTable.delete(adapter, executor, step.table_name,
          Drift::SchemaTable::KIND_COLUMN, step.tag)
      end

      private def run_rename_column(adapter, executor, step : Kind::RenameColumn) : Nil
        search_tags = drop_search_indexes(adapter, executor, step)
        executor.exec(
          "ALTER TABLE #{adapter.quote_ident(step.table_name)} " \
          "RENAME COLUMN #{adapter.quote_ident(step.from_name)} TO #{adapter.quote_ident(step.to_name)}"
        )
        # Update prostore_schema's current_name. We re-fetch the field's full
        # definition from the row's stored definition (unchanged by a rename).
        executor.exec(
          "UPDATE #{adapter.quote_ident(Migration::Bookkeeping::SCHEMA_TABLE)} " \
          "SET current_name = #{adapter.placeholder(1)} " \
          "WHERE table_name = #{adapter.placeholder(2)} AND " \
          "kind = #{adapter.placeholder(3)} AND tag = #{adapter.placeholder(4)}",
          step.to_name, step.table_name, Drift::SchemaTable::KIND_COLUMN, step.tag,
        )
        rename_in_foreign_keys(adapter, executor, step)
        rename_in_indexes(adapter, executor, step)
        search_tags.each do |tag|
          row = single_row(executor, adapter, step.table_name, Drift::SchemaTable::KIND_INDEX, tag)
          adapter.create_index(executor, step.table_name, row.to_index)
        end
        rename_enum_check(adapter, executor, step) if adapter.is_a?(Prostore::Adapter::Postgres::Adapter)
      end

      # The full-text table of SQLite refers to the columns and the primary key by
      # name and does not follow a rename, so it has to be built again. Returns the
      # tags of the dropped indexes.
      private def drop_search_indexes(adapter, executor, step : Kind::RenameColumn) : Array(Int32)
        return [] of Int32 unless adapter.is_a?(Prostore::Adapter::SQLite::Adapter)
        rows = Drift::SchemaTable.for_table(adapter, executor, step.table_name)
        primary = rows.any? { |row| row.kind == Drift::SchemaTable::KIND_COLUMN && row.tag == step.tag && row.primary }
        rows.compact_map do |row|
          next unless row.kind == Drift::SchemaTable::KIND_INDEX && (index = row.to_index).search?
          next unless primary || index.columns.includes?(step.from_name)
          adapter.drop_index(executor, index)
          row.tag
        end
      end

      # Foreign keys follow a renamed column in the database; do the same in
      # `prostore_schema`.
      private def rename_in_foreign_keys(adapter, executor, step : Kind::RenameColumn) : Nil
        rename = ->(names : Array(String)) { names.map { |name| name == step.from_name ? step.to_name : name } }
        Drift::SchemaTable.all(adapter, executor).each do |row|
          next unless row.kind == Drift::SchemaTable::KIND_FOREIGN_KEY
          columns = row.fk_columns
          references = row.fk_references_columns
          columns = columns.try { |names| rename.call(names) } if row.table_name == step.table_name
          references = references.try { |names| rename.call(names) } if row.fk_references_table == step.table_name
          next if columns == row.fk_columns && references == row.fk_references_columns
          Drift::SchemaTable.upsert(adapter, executor, row.copy_with(fk_columns: columns, fk_references_columns: references))
        end
      end

      # So do indexes. A later step may create one again from this definition.
      private def rename_in_indexes(adapter, executor, step : Kind::RenameColumn) : Nil
        Drift::SchemaTable.for_table(adapter, executor, step.table_name).each do |row|
          next unless row.kind == Drift::SchemaTable::KIND_INDEX
          columns = row.index_columns.try(&.map { |name| name == step.from_name ? step.to_name : name })
          where = row.index_where_sql.try { |sql| Schema::Condition.rename(sql, {step.from_name => step.to_name}) }
          next if columns == row.index_columns && where == row.index_where_sql
          Drift::SchemaTable.upsert(adapter, executor, row.copy_with(index_columns: columns, index_where_sql: where))
        end
      end

      # Keep the name of the CHECK in line with the column name, so that a new
      # column can take the old name.
      private def rename_enum_check(adapter, executor, step : Kind::RenameColumn) : Nil
        row = single_row(executor, adapter, step.table_name, Drift::SchemaTable::KIND_COLUMN, step.tag)
        field = enum_field_from(row)
        return if field.nil?
        old_name = Prostore::Adapter::Postgres::Introspect.enum_checks(executor, step.table_name, step.to_name).first?
        new_name = field.enum_check_constraint_name(step.table_name)
        return if old_name.nil? || old_name == new_name
        executor.exec(
          "ALTER TABLE #{adapter.quote_ident(step.table_name)} " \
          "RENAME CONSTRAINT #{adapter.quote_ident(old_name)} TO #{adapter.quote_ident(new_name)}")
      end

      private def run_add_index(adapter, executor, step : Kind::AddIndex) : Nil
        case adapter
        when Prostore::Adapter::Postgres::Adapter
          if adapter.supports_concurrent_index?
            run_add_index_concurrent_pg(adapter, executor, step)
          else
            adapter.create_index(executor, step.table_name, step.index)
          end
        else
          adapter.create_index(executor, step.table_name, step.index)
        end
        Drift::SchemaTable.upsert_index(adapter, executor, step.table_name, step.index)
      end

      # Postgres CONCURRENTLY index build with INVALID-index recovery. If a
      # previous attempt failed mid-flight, PG marks the index as INVALID
      # and won't use it for queries. We drop it CONCURRENTLY before
      # retrying so the next CREATE INDEX CONCURRENTLY can succeed.
      private def run_add_index_concurrent_pg(adapter, executor, step : Kind::AddIndex) : Nil
        invalid = Prostore::Adapter::Postgres::Introspect.invalid_index?(executor, step.index.name)

        if invalid
          executor.exec(
            "DROP INDEX CONCURRENTLY IF EXISTS #{adapter.quote_ident(step.index.name)}"
          )
        end

        executor.exec(
          Prostore::Adapter::Postgres::DDL.render_create_index(
            step.table_name, step.index, concurrently: true)
        )
      end

      private def run_drop_index(adapter, executor, step : Kind::DropIndex) : Nil
        row = single_row(executor, adapter, step.table_name, Drift::SchemaTable::KIND_INDEX, step.tag)
        adapter.drop_index(executor, row.to_index.copy_with(name: step.index_name))
        Drift::SchemaTable.delete(adapter, executor, step.table_name,
          Drift::SchemaTable::KIND_INDEX, step.tag)
      end

      private def run_rename_index(adapter, executor, step : Kind::RenameIndex) : Nil
        # SQLite has no ALTER INDEX RENAME — the portable path is drop +
        # recreate. We need the definition to recreate, read from prostore_schema.
        case adapter
        when Prostore::Adapter::SQLite::Adapter
          row = single_row(executor, adapter, step.table_name, Drift::SchemaTable::KIND_INDEX, step.tag)

          index = row.to_index
          adapter.drop_index(executor, index.copy_with(name: step.from_name))
          adapter.create_index(executor, step.table_name, index.copy_with(name: step.to_name))
        else
          executor.exec("ALTER INDEX #{adapter.quote_ident(step.from_name)} RENAME TO #{adapter.quote_ident(step.to_name)}")
        end

        executor.exec(
          "UPDATE #{adapter.quote_ident(Migration::Bookkeeping::SCHEMA_TABLE)} " \
          "SET current_name = #{adapter.placeholder(1)} " \
          "WHERE table_name = #{adapter.placeholder(2)} AND " \
          "kind = #{adapter.placeholder(3)} AND tag = #{adapter.placeholder(4)}",
          step.to_name, step.table_name, Drift::SchemaTable::KIND_INDEX, step.tag,
        )
      end

      # ---- Multi-phase handlers --------------------------------------------

      # Add the column without its default, fill it, and rebuild the table with it.
      private def add_computed_column_sqlite(adapter, executor, step : Kind::AddColumn) : Nil
        table, field = step.table_name, step.field
        col_def = Prostore::Adapter::SQLite::DDL.render_column(nullable_without_default(field), table)
        executor.exec("ALTER TABLE #{adapter.quote_ident(table)} ADD COLUMN #{col_def}")
        executor.exec("UPDATE #{adapter.quote_ident(table)} SET #{adapter.quote_ident(field.name)} = (#{field.default_sql})")
        normalize_decimals(adapter, executor, table, field.name, field.portable_type)
        Drift::SchemaTable.upsert_field(adapter, executor, table, field)
        not_null = Kind::ApplyNotNull.new(table, field.name, field.default_sql) unless field.nullable
        rebuild_sqlite_table(adapter, executor, table, not_null: not_null, default_field: field)
      end

      private def nullable_without_default(field : Schema::Field) : Schema::Field
        Schema::Field.new(
          tag: field.tag,
          name: field.name,
          crystal_type: field.crystal_type,
          portable_type: field.portable_type,
          nullable: true,
          primary: field.primary,
          auto_increment: field.auto_increment,
          has_default: false,
          default_sql: nil,
          has_backfill: field.has_backfill,
          backfill_sql: field.backfill_sql,
          has_lazy: field.has_lazy,
          enum_members: field.enum_members,
          enum_is_flags: field.enum_is_flags,
        )
      end

      private def run_add_column_nullable(adapter, executor, step : Kind::AddColumnNullable) : Nil
        # Force nullable AND strip the default. The default is reapplied by
        # ApplyNotNull. Without this, ADD COLUMN would populate existing rows
        # with the default, defeating BackfillSqlExpr's WHERE col IS NULL.
        stripped = nullable_without_default(step.field)
        col_def = case adapter
                  when Prostore::Adapter::SQLite::Adapter
                    Prostore::Adapter::SQLite::DDL.render_column(stripped, step.table_name)
                  when Prostore::Adapter::Postgres::Adapter
                    Prostore::Adapter::Postgres::DDL.render_column(stripped, step.table_name)
                  else
                    raise Prostore::MigrationError.new("AddColumnNullable not implemented for adapter #{adapter.class}")
                  end
        executor.exec("ALTER TABLE #{adapter.quote_ident(step.table_name)} ADD COLUMN #{col_def}")

        # Record the column as it is now. If the migration is aborted before
        # ApplyNotNull, the next one sees that the column is unfinished.
        Drift::SchemaTable.upsert_field(adapter, executor, step.table_name, stripped)
        row = single_row(executor, adapter, step.table_name, Drift::SchemaTable::KIND_COLUMN, step.field.tag)
        Drift::SchemaTable.upsert(adapter, executor, row.copy_with(not_null_pending: true))
      end

      private def run_backfill_sql_expr(adapter, executor, step : Kind::BackfillSqlExpr) : Nil
        # ADR-0009 invariant 3: WHERE col IS NULL is the correctness predicate;
        # the loop is idempotent under retry because re-running skips
        # already-populated rows.
        executor.exec(
          "UPDATE #{adapter.quote_ident(step.table_name)} " \
          "SET #{adapter.quote_ident(step.column_name)} = #{step.sql_expr} " \
          "WHERE #{adapter.quote_ident(step.column_name)} IS NULL"
        )
        row = Drift::SchemaTable.for_table(adapter, executor, step.table_name).find do |managed|
          managed.kind == Drift::SchemaTable::KIND_COLUMN && managed.current_name == step.column_name
        end
        normalize_decimals(adapter, executor, step.table_name, step.column_name, row.try(&.portable_type))
      end

      # SQL can produce any text for a decimal, `10` as well as `10.0`.
      private def normalize_decimals(adapter, executor, table : String, column : String, portable_type : String?) : Nil
        return unless portable_type == "decimal" && adapter.is_a?(Prostore::Adapter::SQLite::Adapter)
        Records.normalize_decimals(adapter, executor, table, column)
      rescue ex : SQLite3::Exception
        raise ex unless ex.message.try(&.includes?("UNIQUE constraint failed"))
        raise Prostore::MigrationError.new(
          "Cannot convert the decimals of #{table}.#{column} to the form `save` writes: two rows have the same " \
          "number in a unique column, such as `10` and `10.0`. Fix the data and run the migration again.", cause: ex)
      end

      private def run_backfill_crystal_lambda(adapter, executor, step : Kind::BackfillCrystalLambda,
                                              model_lookup : Hash(String, Prostore::Model.class)) : Nil
        model = model_lookup[step.table_name]?
        unless model
          raise Prostore::MigrationError.new(
            "Crystal-lambda backfill on #{step.table_name} field tag #{step.field_tag} " \
            "needs the model in the migration set. Either include the model class or " \
            "switch the backfill to a SQL.expr."
          )
        end
        fields_by_tag = model.prostore_schema.fields.to_h { |field| {field.tag, field.name} }
        live_names = {} of String => String
        Drift::SchemaTable.for_table(adapter, executor, step.table_name).each do |row|
          next unless row.kind == Drift::SchemaTable::KIND_COLUMN
          # Still NULL in some or all rows, which a non-null field cannot load.
          next if row.not_null_pending
          if name = fields_by_tag[row.tag]?
            live_names[row.current_name] = name
          end
        end
        model.__prostore_run_backfill(adapter, executor, step.field_tag, live_names)
      end

      private def run_apply_not_null(adapter, executor, step : Kind::ApplyNotNull) : Nil
        case adapter
        when Prostore::Adapter::SQLite::Adapter
          apply_not_null_sqlite(adapter, executor, step)
        when Prostore::Adapter::Postgres::Adapter
          apply_not_null_postgres(adapter, executor, step)
        else
          raise Prostore::MigrationError.new("ApplyNotNull not implemented for adapter #{adapter.class}")
        end

        row = Drift::SchemaTable.for_table(adapter, executor, step.table_name).find do |managed|
          managed.kind == Drift::SchemaTable::KIND_COLUMN && managed.current_name == step.column_name
        end
        return if row.nil?
        Drift::SchemaTable.upsert(adapter, executor, row.copy_with(
          nullable: false, not_null_pending: nil,
          has_default: row.has_default || !step.default_sql.nil?,
          default_sql: step.default_sql,
        ))
      end

      private def apply_not_null_postgres(adapter, executor, step : Kind::ApplyNotNull) : Nil
        # Postgres has native ALTER COLUMN — no table rebuild needed.
        executor.exec(
          "ALTER TABLE #{adapter.quote_ident(step.table_name)} " \
          "ALTER COLUMN #{adapter.quote_ident(step.column_name)} SET NOT NULL"
        )
        if d = step.default_sql
          executor.exec(
            "ALTER TABLE #{adapter.quote_ident(step.table_name)} " \
            "ALTER COLUMN #{adapter.quote_ident(step.column_name)} SET DEFAULT (#{d})"
          )
        end
      end

      private def apply_not_null_sqlite(adapter, executor, step : Kind::ApplyNotNull) : Nil
        rebuild_sqlite_table(adapter, executor, step.table_name, not_null: step)
      end

      # ---- SQLite table rebuild ----------------------------------------------

      # Rebuild `table` with every column, constraint and index it has now,
      # except for the given changes:
      #   - `not_null`:     tighten this column and set its default
      #   - `enum_field`:   use this field's members for its CHECK
      #   - `default_field`: use this field's default
      #   - `drop_fk_tag`:  leave out this managed foreign key
      #   - `new_fk_clause`: add this foreign key
      #
      # `PRAGMA table_info` and `foreign_key_list` report neither CHECK
      # constraints nor foreign-key names, so those come from `prostore_schema`.
      private def rebuild_sqlite_table(adapter : Prostore::Adapter::SQLite::Adapter, executor,
                                       table : String,
                                       not_null : Kind::ApplyNotNull? = nil,
                                       enum_field : Schema::Field? = nil,
                                       default_field : Schema::Field? = nil,
                                       drop_fk_tag : Int32? = nil,
                                       new_fk_clause : String? = nil) : Nil
        live_table = adapter.introspect_table(table, executor)
        rows = Drift::SchemaTable.for_table(adapter, executor, table)
        managed_columns = rows.select { |row| row.kind == Drift::SchemaTable::KIND_COLUMN }
        managed_fks = rows.select { |row| row.kind == Drift::SchemaTable::KIND_FOREIGN_KEY }

        col_defs = live_table.columns.map do |col|
          field = if enum_field && enum_field.name == col.name
                    enum_field
                  else
                    managed_columns.find { |row| row.current_name == col.name }.try { |row| enum_field_from(row) }
                  end
          check = field.try { |enum_column| Prostore::Adapter::SQLite::DDL.render_enum_check(enum_column, table) }
          tighten = not_null if not_null && not_null.column_name == col.name
          default = if default_field && default_field.name == col.name
                      default_field.default_sql
                    else
                      tighten.try(&.default_sql) || col.default_text
                    end
          render_live_column(adapter, col, check, !tighten.nil?, default)
        end

        fk_clauses = [] of String
        live_table.foreign_keys.each do |live_fk|
          row = take_managed_fk(managed_fks, live_fk)
          next if row && row.tag == drop_fk_tag
          fk_clauses << render_live_fk_clause(adapter, live_fk, row.try(&.current_name))
        end
        fk_clauses << new_fk_clause if new_fk_clause

        mapping = live_table.columns.map do |col|
          {old_expr: adapter.quote_ident(col.name), new_name: col.name}
        end

        Prostore::Adapter::SQLite::Rebuild.rebuild(
          adapter, executor, table, col_defs, fk_clauses, mapping,
          Prostore::Adapter::SQLite::Rebuild.capture_index_statements(executor, table),
        )
      end

      # The managed row of a live foreign key, removed from `rows`: two foreign
      # keys on the same columns are matched to one row each.
      private def take_managed_fk(rows : Array(Drift::SchemaTable::Row),
                                  live_fk : Adapter::LiveForeignKey) : Drift::SchemaTable::Row?
        same_columns = rows.select { |row| row.fk_columns == live_fk.columns }
        match = same_columns.find do |row|
          row.fk_references_table == live_fk.references_table &&
            row.fk_on_delete == live_fk.on_delete.to_s && row.fk_on_update == live_fk.on_update.to_s
        end || same_columns.first?
        rows.delete(match) if match
        match
      end

      # The parts of an enum field that its CHECK depends on; nil for others.
      private def enum_field_from(row : Drift::SchemaTable::Row) : Schema::Field?
        members = row.enum_members
        portable_type = row.portable_type
        return if members.nil? || portable_type.nil?
        Schema::Field.new(
          tag: row.tag,
          name: row.current_name,
          crystal_type: "",
          portable_type: portable_type,
          nullable: row.nullable || false,
          primary: row.primary || false,
          auto_increment: row.auto_increment || false,
          has_default: row.has_default || false,
          default_sql: row.default_sql,
          has_backfill: row.has_backfill || false,
          backfill_sql: row.backfill_sql,
          has_lazy: row.has_lazy || false,
          enum_members: members,
          enum_is_flags: row.enum_is_flags || false,
        )
      end

      private def render_live_column(adapter, col : Adapter::LiveColumn, check : String?,
                                     not_null : Bool, default : String?) : String
        parts = [adapter.quote_ident(col.name), col.type_text] of String

        if col.primary && col.auto_increment
          parts << "PRIMARY KEY AUTOINCREMENT"
        elsif col.primary
          parts << "PRIMARY KEY"
        end
        parts << "NOT NULL" if not_null || !col.nullable
        if default
          parts << "DEFAULT #{render_live_default(default)}"
        end
        parts << check if check
        parts.join(' ')
      end

      # SQLite reports an expression default without its parentheses, which
      # DEFAULT requires. A single word or a double-quoted string stays as it
      # is: SQLite accepts `DEFAULT "x"` but not `DEFAULT ("x")`.
      private def render_live_default(default : String) : String
        default.matches?(/\A(?:\w+|"(?:[^"]|"")*")\z/) ? default : "(#{default})"
      end

      # ---- Foreign-key handlers --------------------------------------------

      private def run_add_foreign_key(adapter, executor, step : Kind::AddForeignKey, pk_lookup) : Nil
        case adapter
        when Prostore::Adapter::SQLite::Adapter
          add_foreign_key_sqlite(adapter, executor, step, pk_lookup)
        when Prostore::Adapter::Postgres::Adapter
          add_foreign_key_postgres(adapter, executor, step, pk_lookup)
        else
          raise Prostore::MigrationError.new("AddForeignKey not implemented for adapter #{adapter.class}")
        end
        Drift::SchemaTable.upsert_foreign_key(adapter, executor, step.table_name, step.foreign_key)
      end

      private def run_drop_foreign_key(adapter, executor, step : Kind::DropForeignKey) : Nil
        case adapter
        when Prostore::Adapter::SQLite::Adapter
          drop_foreign_key_sqlite(adapter, executor, step)
        when Prostore::Adapter::Postgres::Adapter
          drop_foreign_key_postgres(adapter, executor, step)
        else
          raise Prostore::MigrationError.new("DropForeignKey not implemented for adapter #{adapter.class}")
        end
        Drift::SchemaTable.delete(adapter, executor, step.table_name,
          Drift::SchemaTable::KIND_FOREIGN_KEY, step.tag)
      end

      private def add_foreign_key_postgres(adapter, executor, step : Kind::AddForeignKey, pk_lookup) : Nil
        # Postgres online-FK pattern (ADR-0012): ADD CONSTRAINT NOT VALID
        # is fast (no row scan; only a brief ACCESS EXCLUSIVE for the
        # catalog write). VALIDATE CONSTRAINT runs the actual row check
        # online, holding only SHARE UPDATE EXCLUSIVE — concurrent reads
        # AND writes proceed during validation. The end state is identical
        # to a plain ADD CONSTRAINT but without the multi-minute lock.
        #
        # Idempotent under retry: we check pg_constraint and skip ADD if
        # already present; VALIDATE on an already-valid constraint is a
        # cheap no-op.
        fk = step.foreign_key
        ref_cols = fk.references_columns.empty? ? (pk_lookup[fk.references_table]? || [] of String) : fk.references_columns
        if ref_cols.empty?
          raise Prostore::MigrationError.new(
            "Cannot resolve target PK for FK #{fk.tag} → #{fk.references_table}; " \
            "ensure the target model is in the migration set."
          )
        end
        src = fk.columns.map { |col| adapter.quote_ident(col) }.join(", ")
        tgt = ref_cols.map { |col| adapter.quote_ident(col) }.join(", ")
        on_del = Prostore::Adapter::Postgres::DDL.render_action(fk.on_delete)
        on_upd = Prostore::Adapter::Postgres::DDL.render_action(fk.on_update)

        already_present = Prostore::Adapter::Postgres::Introspect.constraint?(executor, step.table_name, fk.name)

        unless already_present
          executor.exec(
            "ALTER TABLE #{adapter.quote_ident(step.table_name)} " \
            "ADD CONSTRAINT #{adapter.quote_ident(fk.name)} " \
            "FOREIGN KEY (#{src}) REFERENCES #{adapter.quote_ident(fk.references_table)} (#{tgt}) " \
            "ON DELETE #{on_del} ON UPDATE #{on_upd} NOT VALID"
          )
        end

        executor.exec(
          "ALTER TABLE #{adapter.quote_ident(step.table_name)} " \
          "VALIDATE CONSTRAINT #{adapter.quote_ident(fk.name)}"
        )
      end

      private def drop_foreign_key_postgres(adapter, executor, step : Kind::DropForeignKey) : Nil
        executor.exec(
          "ALTER TABLE #{adapter.quote_ident(step.table_name)} " \
          "DROP CONSTRAINT IF EXISTS #{adapter.quote_ident(step.constraint_name)}"
        )
      end

      private def add_foreign_key_sqlite(adapter, executor, step : Kind::AddForeignKey, pk_lookup) : Nil
        rebuild_sqlite_table(adapter, executor, step.table_name,
          new_fk_clause: render_managed_fk_clause(adapter, step.foreign_key, pk_lookup))
      end

      private def drop_foreign_key_sqlite(adapter, executor, step : Kind::DropForeignKey) : Nil
        rebuild_sqlite_table(adapter, executor, step.table_name, drop_fk_tag: step.tag)
      end

      private def render_live_fk_clause(adapter, fk : Adapter::LiveForeignKey, fk_name_for_tag : String?) : String
        src = fk.columns.map { |col| adapter.quote_ident(col) }.join(", ")
        tgt = fk.references_columns.map { |col| adapter.quote_ident(col) }.join(", ")
        on_del = Prostore::Adapter::SQLite::DDL.render_action(fk.on_delete)
        on_upd = Prostore::Adapter::SQLite::DDL.render_action(fk.on_update)

        if fk_name_for_tag
          "CONSTRAINT #{adapter.quote_ident(fk_name_for_tag)} FOREIGN KEY (#{src}) " \
          "REFERENCES #{adapter.quote_ident(fk.references_table)} (#{tgt}) " \
          "ON DELETE #{on_del} ON UPDATE #{on_upd}"
        else
          "FOREIGN KEY (#{src}) REFERENCES #{adapter.quote_ident(fk.references_table)} (#{tgt}) " \
          "ON DELETE #{on_del} ON UPDATE #{on_upd}"
        end
      end

      private def render_managed_fk_clause(adapter, fk : Schema::ForeignKey, pk_lookup) : String
        ref_cols = fk.references_columns.empty? ? (pk_lookup[fk.references_table]? || [] of String) : fk.references_columns
        if ref_cols.empty?
          raise Prostore::MigrationError.new(
            "Cannot resolve target PK for FK #{fk.tag} → #{fk.references_table}; ensure the target model is in the migration set."
          )
        end
        src = fk.columns.map { |col| adapter.quote_ident(col) }.join(", ")
        tgt = ref_cols.map { |col| adapter.quote_ident(col) }.join(", ")
        on_del = Prostore::Adapter::SQLite::DDL.render_action(fk.on_delete)
        on_upd = Prostore::Adapter::SQLite::DDL.render_action(fk.on_update)
        "CONSTRAINT #{adapter.quote_ident(fk.name)} FOREIGN KEY (#{src}) " \
        "REFERENCES #{adapter.quote_ident(fk.references_table)} (#{tgt}) " \
        "ON DELETE #{on_del} ON UPDATE #{on_upd}"
      end

      private def single_row(executor, adapter, table : String, kind : String, tag : Int32) : Drift::SchemaTable::Row
        Drift::SchemaTable.find(adapter, executor, table, kind, tag) ||
          raise Prostore::MigrationError.new("Bookkeeping row missing for #{table}/#{kind}/tag=#{tag}")
      end

      # ---- AlterDefault -------------------------------------------------------

      private def run_alter_default(adapter, executor, step : Kind::AlterDefault) : Nil
        field = step.field
        case adapter
        when Prostore::Adapter::SQLite::Adapter
          rebuild_sqlite_table(adapter, executor, step.table_name, default_field: field)
          # Rows with the old default, which older versions did not store the way `save` does.
          normalize_decimals(adapter, executor, step.table_name, field.name, field.portable_type)
        when Prostore::Adapter::Postgres::Adapter
          default = field.default_sql
          executor.exec(
            "ALTER TABLE #{adapter.quote_ident(step.table_name)} " \
            "ALTER COLUMN #{adapter.quote_ident(field.name)} " +
            (default ? "SET DEFAULT (#{default})" : "DROP DEFAULT")
          )
        else
          raise Prostore::MigrationError.new("AlterDefault not implemented for adapter #{adapter.class}")
        end
        row = single_row(executor, adapter, step.table_name, Drift::SchemaTable::KIND_COLUMN, field.tag)
        Drift::SchemaTable.upsert(adapter, executor, row.copy_with(
          has_default: field.has_default, default_sql: field.default_sql))
      end

      # ---- AlterEnumMembers (ADR-0016) ------------------------------------
      #
      # Swap an enum column's CHECK constraint so the widened member set is
      # accepted. The validator has already rejected removals/value changes,
      # so the new CHECK is always at least as permissive as the old one.

      private def run_alter_enum_members(adapter, executor, step : Kind::AlterEnumMembers) : Nil
        case adapter
        when Prostore::Adapter::SQLite::Adapter
          alter_enum_members_sqlite(adapter, executor, step)
        when Prostore::Adapter::Postgres::Adapter
          alter_enum_members_postgres(adapter, executor, step)
        else
          raise Prostore::MigrationError.new(
            "AlterEnumMembers not implemented for adapter #{adapter.class}"
          )
        end
        row = single_row(executor, adapter, step.table_name, Drift::SchemaTable::KIND_COLUMN, step.field.tag)
        Drift::SchemaTable.upsert(adapter, executor, row.copy_with(
          enum_members: step.field.enum_members, enum_is_flags: step.field.enum_is_flags))
      end

      private def alter_enum_members_postgres(adapter, executor, step : Kind::AlterEnumMembers) : Nil
        new_check = Prostore::Adapter::Postgres::DDL.render_enum_check(step.field, step.table_name) ||
                    raise Prostore::MigrationError.new(
                      "AlterEnumMembers: field #{step.field.name} carries no enum_members"
                    )
        # `CONSTRAINT name CHECK (...)` strips down to `ADD CONSTRAINT name CHECK (...)`.
        # render_enum_check returns the full clause; we want everything after `CONSTRAINT`.
        constraint_name = step.field.enum_check_constraint_name(step.table_name)
        body_index = new_check.index(" CHECK (") ||
                     raise Prostore::MigrationError.new("malformed CHECK clause from render_enum_check")
        check_body = new_check[body_index + 1..]
        qt = adapter.quote_ident(step.table_name)
        qc = adapter.quote_ident(constraint_name)
        # Older versions kept the constraint name when a column was renamed.
        Prostore::Adapter::Postgres::Introspect.enum_checks(executor, step.table_name, step.field.name).each do |name|
          executor.exec("ALTER TABLE #{qt} DROP CONSTRAINT #{adapter.quote_ident(name)}")
        end
        executor.exec("ALTER TABLE #{qt} ADD CONSTRAINT #{qc} #{check_body}")
      end

      private def alter_enum_members_sqlite(adapter, executor, step : Kind::AlterEnumMembers) : Nil
        rebuild_sqlite_table(adapter, executor, step.table_name, enum_field: step.field)
      end
    end
  end
end
