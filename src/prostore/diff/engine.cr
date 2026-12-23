require "json"
require "../schema"
require "../drift/schema_table"
require "./operation"

module Prostore
  module Diff
    # Pure function: (desired model definitions, prostore_schema rows) →
    # ordered list of Operations.
    #
    # Compares each model's `Schema::Definition` against the rows in
    # `prostore_schema` (which is the library's record of the actual DB by
    # tag). Per-tag identity (ADR-0002) drives rename detection; reservations
    # (ADR-0008) drive drop detection. Type changes are detected here and
    # surfaced via the validator (ADR-0003).
    #
    # The engine does NOT consult live SQL DB metadata — that's the drift
    # detector's job. It trusts `prostore_schema` to reflect the actual DB
    # state, since the migration runner updates that table atomically with
    # each successful step.
    module Engine
      extend self

      # Top-level: diff every model in `models` against the schema-table
      # rows; produce the full ordered operation list.
      #
      # Tables in `models` whose name doesn't appear in `schema_rows` get
      # `CreateTable`. Tables in `schema_rows` whose name doesn't appear in
      # `models` are left alone — drop-table is the drift detector's
      # responsibility; an unmanaged table is the operator's problem.
      def diff(models : Array(Prostore::Model.class),
               schema_rows : Array(Drift::SchemaTable::Row)) : Array(Operation::Any)
        ops = [] of Operation::Any
        rows_by_table = schema_rows.group_by(&.table_name)

        # Split models by whether they need a CreateTable. Existing tables can
        # be diffed in declaration order (FKs go through their own steps).
        # New-table creates must be topologically ordered: a table referenced
        # by another's FK must be created first.
        new_models = [] of Prostore::Model.class
        existing_models = [] of Prostore::Model.class
        models.each do |model_class|
          if (rows_by_table[model_class.prostore_schema.table_name]? || [] of Drift::SchemaTable::Row).empty?
            new_models << model_class
          else
            existing_models << model_class
          end
        end

        topological_sort(new_models).each do |model_class|
          ops << Operation::CreateTable.new(model_class.prostore_schema)
        end

        existing_models.each do |model_class|
          definition = model_class.prostore_schema
          rows = rows_by_table[definition.table_name]
          ops.concat(diff_table(definition, rows))
        end

        # Across tables: drop foreign keys before the columns and tables they
        # need, create tables before foreign keys that reference them.
        ops.sort_by { |op| phase(op) }
      end

      # Order new tables so a table is created after every table its foreign
      # keys reference. Edges are restricted to the new-models set: FKs that
      # reference an already-existing table need no ordering constraint.
      #
      # Also used by `Prostore.delete_all` (reversed) to derive safe DELETE order.
      def topological_sort(new_models : Array(Prostore::Model.class)) : Array(Prostore::Model.class)
        new_names = new_models.map(&.prostore_table_name).to_set
        by_name = new_models.to_h { |model| {model.prostore_table_name, model} }

        result = [] of Prostore::Model.class
        visited = Set(String).new
        visiting = Set(String).new

        visit = uninitialized String -> Nil
        visit = ->(name : String) do
          return if visited.includes?(name)
          if visiting.includes?(name)
            raise Prostore::SchemaError.new(
              "Foreign-key cycle among new tables: #{visiting.to_a.sort.join(", ")}"
            )
          end
          visiting << name

          model = by_name[name]
          model.prostore_schema.foreign_keys.each do |fk|
            next if fk.references_table == name # self-FK: no ordering constraint
            visit.call(fk.references_table) if new_names.includes?(fk.references_table)
          end

          visiting.delete(name)
          visited << name
          result << model
          nil
        end

        new_models.each { |model| visit.call(model.prostore_table_name) }
        result
      end

      private def phase(op : Operation::Any) : Int32
        case op
        when Operation::DropForeignKey then 0
        when Operation::DropIndex      then 1
        when Operation::CreateTable    then 2
        when Operation::AddForeignKey  then 4
        else                                3
        end
      end

      # Per-table diff. Visible for unit testing.
      #
      # Order: drop foreign keys, drop indexes, change columns, then rename and
      # add indexes, add foreign keys. Nothing is dropped while something else
      # needs it, and names are free before they are used again.
      def diff_table(definition : Schema::Definition,
                     rows : Array(Drift::SchemaTable::Row)) : Array(Operation::Any)
        dropped_fks, added_fks = diff_foreign_keys(definition, rows)
        dropped_indexes, other_indexes = diff_indexes(definition, rows)
        dropped_fks + dropped_indexes + diff_fields(definition, rows) + other_indexes + added_fks
      end

      # ---- internals --------------------------------------------------------

      # Order of column changes:
      #   1. add columns with a new name. Their backfill can read columns that
      #      are dropped or renamed below.
      #   2. rename columns. A dropped column whose name is used again is moved
      #      out of the way first.
      #   3. change enums and defaults, finish incomplete columns
      #   4. add columns that reuse a name
      #   5. drop columns, last: if a backfill fails, their data is still there
      private def diff_fields(definition : Schema::Definition,
                              rows : Array(Drift::SchemaTable::Row)) : Array(Operation::Any)
        table = definition.table_name
        ops = [] of Operation::Any
        existing = rows.select { |row| row.kind == Drift::SchemaTable::KIND_COLUMN }
          .to_h { |row| {row.tag, row} }
        desired = definition.fields.to_h { |field| {field.tag, field} }

        # Each drop must correspond to a `reserved` tag in the model — otherwise
        # the model has lost track of a column without an explicit reservation.
        dropped = existing.values.reject { |row| desired.has_key?(row.tag) }
        dropped.each do |row|
          next if definition.reserved_field_tags.includes?(row.tag)
          raise Prostore::SchemaError.new(
            "Field tag #{row.tag} (column '#{row.current_name}') exists in the database " \
            "for table '#{table}' but is neither declared nor reserved " \
            "in the model. Add `reserved #{row.tag}` to drop it (ADR-0002)."
          )
        end

        existing_names = existing.values.map(&.current_name).to_set
        added = definition.fields.reject { |field| existing.has_key?(field.tag) }
        reusing, fresh = added.partition { |field| existing_names.includes?(field.name) }
        fresh.each { |field| ops << Operation::AddField.new(table, field) }

        desired_names = definition.fields.map(&.name).to_set
        drops = dropped.map do |row|
          name = row.current_name
          if desired_names.includes?(name)
            parked = "prostore_old_#{row.tag}"
            ops << Operation::RenameField.new(table, row.tag, name, parked)
            name = parked
          end
          Operation::DropField.new(table, row.tag, name)
        end

        renames = desired.compact_map do |tag, field|
          row = existing[tag]?
          {tag, row.current_name, field.name} if row && row.current_name != field.name
        end
        order_renames(renames).each do |(tag, from, to)|
          ops << Operation::RenameField.new(table, tag, from, to)
        end

        # ADR-0016: enum member set has been extended (additive). The
        # validator has already rejected removals and value changes; here we
        # only emit a step when the desired set strictly contains members the
        # stored set does not.
        desired.each do |tag, field|
          row = existing[tag]?
          next unless row
          desired_members = field.enum_members
          next if desired_members.nil?
          stored_members = row.enum_members || [] of Schema::EnumMember
          added = desired_members.reject do |desired_member|
            stored_members.any? { |stored_member| stored_member.name == desired_member.name }
          end
          if !added.empty?
            ops << Operation::AlterEnumMembers.new(definition.table_name, field)
          end
        end

        desired.each do |tag, field|
          row = existing[tag]?
          next unless row
          if row.not_null_pending && !field.nullable
            ops << Operation::CompleteField.new(table, field)
          elsif !row.has_default.nil? && default_of(row.default_sql) != default_of(field.default_sql)
            ops << Operation::AlterDefault.new(table, field)
          end
        end

        reusing.each { |field| ops << Operation::AddField.new(table, field) }
        ops.concat(drops)
        ops
      end

      # `DEFAULT NULL` is the same as no default.
      private def default_of(sql : String?) : String?
        sql == "NULL" ? nil : sql
      end

      # Order {tag, from, to} renames so that every target name is free. A cycle
      # (swapped names) goes through a temporary name.
      private def order_renames(renames : Array({Int32, String, String})) : Array({Int32, String, String})
        pending = renames.dup
        ordered = [] of {Int32, String, String}
        until pending.empty?
          index = pending.index { |(_, _, to)| pending.none? { |(_, from, _)| from == to } }
          if index
            ordered << pending.delete_at(index)
          else
            tag, from, to = pending.shift
            temporary = "prostore_tmp_#{tag}"
            ordered << {tag, from, temporary}
            pending << {tag, temporary, to}
          end
        end
        ordered
      end

      # Returns the drops and the other operations.
      private def diff_indexes(definition : Schema::Definition,
                               rows : Array(Drift::SchemaTable::Row)) : {Array(Operation::Any), Array(Operation::Any)}
        drops = [] of Operation::Any
        adds = [] of Operation::Any
        others = [] of Operation::Any
        existing = rows.select { |row| row.kind == Drift::SchemaTable::KIND_INDEX }
          .to_h { |row| {row.tag, row} }
        desired = definition.indexes.to_h { |idx| {idx.tag, idx} }

        desired.each do |tag, idx|
          unless existing.has_key?(tag)
            adds << Operation::AddIndex.new(definition.table_name, idx)
          end
        end

        existing.each do |tag, row|
          next if desired.has_key?(tag)
          unless definition.reserved_index_tags.includes?(tag)
            raise Prostore::SchemaError.new(
              "Index tag #{tag} (index '#{row.current_name}') exists in the database " \
              "for table '#{definition.table_name}' but is neither declared nor reserved " \
              "in the model. Add `reserved_index #{tag}` to drop it (ADR-0005)."
            )
          end
          drops << Operation::DropIndex.new(definition.table_name, tag, row.current_name)
        end

        renames = desired.compact_map do |tag, idx|
          row = existing[tag]?
          {tag, row.current_name, idx.name} if row && row.current_name != idx.name
        end
        order_renames(renames).each do |(tag, from, to)|
          others << Operation::RenameIndex.new(definition.table_name, tag, from, to)
        end
        {drops, others + adds}
      end

      # Returns the drops and the adds.
      private def diff_foreign_keys(definition : Schema::Definition,
                                    rows : Array(Drift::SchemaTable::Row)) : {Array(Operation::Any), Array(Operation::Any)}
        drops = [] of Operation::Any
        adds = [] of Operation::Any
        existing = rows.select { |row| row.kind == Drift::SchemaTable::KIND_FOREIGN_KEY }
          .to_h { |row| {row.tag, row} }
        desired = definition.foreign_keys.to_h { |fk| {fk.tag, fk} }

        desired.each do |tag, fk|
          unless existing.has_key?(tag)
            adds << Operation::AddForeignKey.new(definition.table_name, fk)
          end
        end

        existing.each do |tag, row|
          next if desired.has_key?(tag)
          unless definition.reserved_foreign_key_tags.includes?(tag)
            raise Prostore::SchemaError.new(
              "Foreign key tag #{tag} (constraint '#{row.current_name}') exists in the database " \
              "for table '#{definition.table_name}' but is neither declared nor reserved " \
              "in the model. Add `reserved_foreign_key #{tag}` to drop it (ADR-0012)."
            )
          end
          drops << Operation::DropForeignKey.new(definition.table_name, tag, row.current_name)
        end
        {drops, adds}
      end
    end
  end
end
