require "../adapter/base"
require "../adapter/live_state"
require "../diff/operation"
require "./schema_table"

module Prostore
  module Drift
    # Drift detection (ADR-0010).
    #
    # Compares the library's record of the schema (`prostore_schema` rows)
    # against what's actually in the database. Resolution:
    #
    #   - Managed column renamed externally       → auto-fix (rename back)
    #   - Managed column dropped externally       → ERROR (data lost)
    #   - Managed column type/nullability altered → ERROR (ADR-0003)
    #   - Managed index dropped or renamed        → auto-fix (recreate / rename back)
    #   - Managed index altered                   → ERROR (ADR-0005)
    #   - Managed foreign key dropped or renamed  → auto-fix (recreate)
    #   - Managed foreign key altered             → ERROR (ADR-0012)
    #   - Unmanaged column / index / table        → tolerate (log)
    #   - Unmanaged name collision with desired   → ERROR
    #
    # The detector is a pure function over (live state, schema rows). The
    # runner prepends the auto-fix operations to its plan before the
    # model-driven diff runs.
    module Detector
      extend self

      record FixableDrift, ops : Array(Diff::Operation::Any)
      record UnmanagedReport, tables : Array(String), columns : Array({String, String}), indexes : Array({String, String})

      def detect(adapter : Prostore::Adapter::Base,
                 executor : Prostore::Adapter::Base::Executor,
                 schema_rows : Array(SchemaTable::Row),
                 unmanaged_table_filter : Array(String) = [] of String) : FixableDrift
        ops = [] of Diff::Operation::Any

        rows_by_table = schema_rows.group_by(&.table_name)
        live_tables = {} of String => Adapter::LiveTable
        live_table_names = rows_by_table.empty? ? [] of String : adapter.introspect_table_names(executor)

        rows_by_table.each do |table_name, rows|
          # If the managed table is missing entirely, that's drift we cannot
          # fix automatically (data is gone). Surface a clear error.
          unless live_table_names.includes?(table_name)
            raise Prostore::DriftError.new(
              "Managed table '#{table_name}' is missing from the database. " \
              "Either restore it from backup, or remove the model and reset " \
              "prostore_schema for that table (ADR-0010)."
            )
          end

          live = live_tables[table_name] = adapter.introspect_table(table_name, executor)
          detect_columns(adapter, table_name, rows, live, ops)
          detect_indexes(adapter, table_name, rows, live, ops)
        end

        # Last, because foreign keys need the columns and unique indexes that
        # are repaired above, also those of other tables.
        renames = ops.select(Diff::Operation::RenameField)
        live_tables.each do |table_name, live|
          detect_foreign_keys(table_name, rows_by_table, live, renames, ops)
        end

        FixableDrift.new(ops)
      end

      # ---- columns ----------------------------------------------------------

      private def detect_columns(adapter : Prostore::Adapter::Base,
                                 table : String,
                                 rows : Array(SchemaTable::Row),
                                 live : Adapter::LiveTable,
                                 ops : Array(Diff::Operation::Any)) : Nil
        managed = rows.select { |row| row.kind == SchemaTable::KIND_COLUMN }
        live_by_name = live.columns.to_h { |col| {col.name, col} }
        missing = managed.count { |row| !live_by_name.has_key?(row.current_name) }

        managed.each do |row|
          live_col = live_by_name[row.current_name]?

          if live_col.nil?
            # The expected column name isn't in live state. Treat it as
            # renamed externally only if that is unambiguous: one managed
            # column is missing, one unmanaged column exists, and their
            # definitions match. Otherwise its data may be gone.
            candidates = live.columns.reject { |col| managed.any? { |mgd| mgd.current_name == col.name } }
            if missing == 1 && candidates.size == 1 && same_definition?(adapter, row, candidates.first)
              live_col = candidates.first
              # Auto-fix: rename live column back to expected name.
              ops << Diff::Operation::RenameField.new(table, row.tag, live_col.name, row.current_name)
            else
              raise Prostore::DriftError.new(
                "Managed column #{table}.#{row.current_name} (tag #{row.tag}) is missing " \
                "from the live database. Restore it manually or reserve the tag in the " \
                "model (ADR-0010, ADR-0008)."
              )
            end
            next
          end

          # Validate definition compatibility.
          stored_nullable = row.nullable || false
          if live_col.nullable != stored_nullable
            raise Prostore::DriftError.new(
              "Managed column #{table}.#{row.current_name} has nullability changed " \
              "externally (#{stored_nullable ? "T?" : "T"} → #{live_col.nullable ? "T?" : "T"}). " \
              "In-place tightening/widening is forbidden (ADR-0003)."
            )
          end
        end
      end

      private def same_definition?(adapter : Prostore::Adapter::Base,
                                   row : SchemaTable::Row,
                                   live_col : Adapter::LiveColumn) : Bool
        portable_type = row.portable_type
        return false if portable_type.nil?
        adapter.column_type(portable_type).compare(live_col.type_text, case_insensitive: true) == 0 &&
          (row.nullable || false) == live_col.nullable &&
          (row.primary || false) == live_col.primary
      end

      # ---- indexes ----------------------------------------------------------

      private def detect_indexes(adapter : Prostore::Adapter::Base,
                                 table : String,
                                 rows : Array(SchemaTable::Row),
                                 live : Adapter::LiveTable,
                                 ops : Array(Diff::Operation::Any)) : Nil
        managed = rows.select { |row| row.kind == SchemaTable::KIND_INDEX }
        columns = rows.select { |row| row.kind == SchemaTable::KIND_COLUMN }.map(&.current_name)
        # The indexes as they will be once columns are renamed back.
        renames = ops.select(Diff::Operation::RenameField).select { |op| op.table_name == table }
          .to_h { |op| {op.from_name, op.to_name} }
        remaining = live.indexes.map do |index|
          index.copy_with(columns: index.columns.map { |name| renames[name]? || name },
            where_sql: index.where_sql.try { |sql| Schema::Condition.rename(sql, renames) })
        end

        missing = managed.reject do |row|
          index = find_index(row, remaining)
          next false if index.nil?
          remaining.delete(index)
          validate_index(adapter, table, row, index, columns)
          true
        end

        missing.each do |row|
          if renamed = remaining.find { |index| same_index?(row, index) }
            remaining.delete(renamed)
            ops << Diff::Operation::RenameIndex.new(table, row.tag, renamed.name, row.current_name)
          else
            # Managed index disappeared from live state. Recreate.
            ops << Diff::Operation::AddIndex.new(table, row.to_index)
          end
        end
      end

      private def validate_index(adapter : Prostore::Adapter::Base, table : String, row : SchemaTable::Row,
                                 live : Adapter::LiveIndex, columns : Array(String)) : Nil
        changed = [] of String
        changed << "UNIQUE flag" if live.unique != (row.index_unique || false)
        if row.to_index.btree?
          stored = row.index_columns || [] of String
          # A name that is not a column (any more) says nothing.
          if live.columns != stored && stored.all? { |name| columns.includes?(name) }
            changed << "columns (#{stored.join(", ")} → #{live.columns.join(", ")})"
          end
          if condition_changed?(adapter, row.index_where_sql, live.where_sql, columns)
            changed << "WHERE clause (#{row.index_where_sql.inspect} → #{live.where_sql.inspect})"
          end
        end
        return if changed.empty?

        raise Prostore::DriftError.new(
          "Managed index #{table}.#{row.current_name} (tag #{row.tag}) has its #{changed.join(" and ")} changed " \
          "externally. Definition changes require a new tag (ADR-0005). Drop the index in the database; " \
          "a dropped one is created again (ADR-0010)."
        )
      end

      # PostgreSQL stores a condition in its own notation, so there only added
      # and removed conditions are found.
      private def condition_changed?(adapter : Prostore::Adapter::Base, stored : String?, live : String?,
                                     columns : Array(String)) : Bool
        return true if stored.nil? != live.nil?
        adapter.is_a?(Prostore::Adapter::SQLite::Adapter) && !Schema::Condition.equivalent?(stored, live, columns)
      end

      # Whether a live index with another name is this one. If in doubt it is not,
      # and the index is created again.
      private def same_index?(row : SchemaTable::Row, live : Adapter::LiveIndex) : Bool
        row.to_index.btree? && live.plain &&
          live.columns == row.index_columns &&
          live.unique == (row.index_unique || false) &&
          Schema::Condition.equivalent?(row.index_where_sql, live.where_sql)
      end

      # Names that PostgreSQL has cut can be the same for several rows, so the
      # columns have to match as well.
      private def find_index(row : SchemaTable::Row, indexes : Array(Adapter::LiveIndex)) : Adapter::LiveIndex?
        indexes.find { |index| index.name == row.current_name } || indexes.find do |index|
          Schema::Identifier.cut?(row.current_name, index.name) &&
            (!row.to_index.btree? || index.columns == row.index_columns)
        end
      end

      # ---- foreign keys -----------------------------------------------------

      # Foreign keys are compared by definition: SQLite does not report names.
      private def detect_foreign_keys(table : String,
                                      rows_by_table : Hash(String, Array(SchemaTable::Row)),
                                      live : Adapter::LiveTable,
                                      renames : Array(Diff::Operation::RenameField),
                                      ops : Array(Diff::Operation::Any)) : Nil
        managed = rows_by_table[table].select do |row|
          row.kind == SchemaTable::KIND_FOREIGN_KEY && names_current?(row, rows_by_table)
        end
        remaining = live.foreign_keys.map { |fk| with_repaired_names(fk, table, renames) }

        missing = managed.reject do |row|
          candidates = remaining.select { |fk| same_foreign_key?(row, fk, rows_by_table) }
          match = candidates.find { |fk| same_name?(row, fk) } || candidates.first?
          next false if match.nil?
          remaining.delete(match)

          unless same_name?(row, match)
            ops << Diff::Operation::DropForeignKey.new(table, row.tag, match.name)
            ops << Diff::Operation::AddForeignKey.new(table, row.to_foreign_key)
          end
          true
        end

        missing.each do |row|
          if altered = remaining.find { |fk| fk.name == row.current_name || fk.columns == row.fk_columns }
            raise Prostore::DriftError.new(
              "Managed foreign key #{table}.#{row.current_name} (tag #{row.tag}) was changed externally: " \
              "it is now (#{altered.columns.join(", ")}) references #{altered.references_table} " \
              "(#{altered.references_columns.join(", ")}), on delete #{altered.on_delete}, on update " \
              "#{altered.on_update}. Restore or drop it in the database; a dropped one is created again (ADR-0010)."
            )
          end
          ops << Diff::Operation::AddForeignKey.new(table, row.to_foreign_key)
        end
      end

      # Versions before 0.7 did not update foreign keys when a column was
      # renamed. Such a row says nothing about the database.
      private def names_current?(row : SchemaTable::Row,
                                 rows_by_table : Hash(String, Array(SchemaTable::Row))) : Bool
        known?(row.fk_columns, rows_by_table[row.table_name]?) &&
          known?(row.fk_references_columns, rows_by_table[row.fk_references_table]?)
      end

      private def known?(names : Array(String)?, rows : Array(SchemaTable::Row)?) : Bool
        return true if names.nil? || rows.nil?
        names.all? do |name|
          rows.any? { |row| row.kind == SchemaTable::KIND_COLUMN && row.current_name == name }
        end
      end

      # The foreign key as it will be once columns are renamed back.
      private def with_repaired_names(fk : Adapter::LiveForeignKey, table : String,
                                      renames : Array(Diff::Operation::RenameField)) : Adapter::LiveForeignKey
        repair = ->(owner : String, names : Array(String)) {
          names.map do |name|
            renames.find { |op| op.table_name == owner && op.from_name == name }.try(&.to_name) || name
          end
        }
        fk.copy_with(columns: repair.call(table, fk.columns),
          references_columns: repair.call(fk.references_table, fk.references_columns))
      end

      private def same_foreign_key?(row : SchemaTable::Row, fk : Adapter::LiveForeignKey,
                                    rows_by_table : Hash(String, Array(SchemaTable::Row))) : Bool
        row.fk_columns == fk.columns &&
          row.fk_references_table == fk.references_table &&
          same_target?(row, fk, rows_by_table) &&
          row.fk_on_delete == fk.on_delete.to_s &&
          row.fk_on_update == fk.on_update.to_s
      end

      # No columns, in the model or in SQLite, stand for the primary key.
      private def same_target?(row : SchemaTable::Row, fk : Adapter::LiveForeignKey,
                               rows_by_table : Hash(String, Array(SchemaTable::Row))) : Bool
        target = rows_by_table[row.fk_references_table]?
        return true if target.nil?
        primary_key = target.select { |candidate| candidate.kind == SchemaTable::KIND_COLUMN && candidate.primary }
          .map(&.current_name)
        expected = row.fk_references_columns || [] of String
        expected = primary_key if expected.empty?
        actual = fk.references_columns.empty? ? primary_key : fk.references_columns
        expected == actual
      end

      private def same_name?(row : SchemaTable::Row, fk : Adapter::LiveForeignKey) : Bool
        fk.name.empty? || Schema::Identifier.same?(row.current_name, fk.name)
      end
    end
  end
end
