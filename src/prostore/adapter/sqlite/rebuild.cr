require "db"
require "../base"
require "./ddl"

module Prostore
  module Adapter
    module SQLite
      # Generic table-rebuild helper for SQLite operations that have no
      # native ALTER counterpart: tightening a column to NOT NULL,
      # adding/removing/changing FK semantics on a non-empty table, etc.
      #
      # The dance:
      #   1. CREATE TABLE <table>__prostore_rebuild (... new schema ...)
      #   2. INSERT INTO __prostore_rebuild SELECT ... FROM <table>
      #   3. DROP TABLE <table>
      #   4. ALTER TABLE __prostore_rebuild RENAME TO <table>
      #   5. Re-create every index and trigger that existed on the old table.
      #
      # SQLite can rename a table in place (RENAME TO), and indexes on the
      # rebuilt table are dropped along with the original table. We capture
      # them before the drop and re-issue CREATE INDEX statements on the new
      # table afterward.
      #
      # Used by ApplyNotNull and by foreign-key changes against non-empty
      # tables.
      module Rebuild
        extend self

        REBUILD_SUFFIX = "__prostore_rebuild"

        # Rebuild `table` so that its column DDL matches `new_columns_sql`
        # (an array of pre-rendered column-def fragments). Foreign-key and
        # other table-level constraints are passed via `new_constraints_sql`.
        # Indexes are re-created from the captured `existing_indexes`.
        #
        # `column_mapping` maps OLD column names to expressions used in the
        # SELECT that copies data: typically `OLD.col` for unchanged columns
        # and a literal/expression for transformed ones. If a column's value
        # need not change between old and new, just pass its name.
        def rebuild(adapter : Prostore::Adapter::SQLite::Adapter,
                    executor : Prostore::Adapter::Base::Executor,
                    table : String,
                    new_columns_sql : Array(String),
                    new_constraints_sql : Array(String),
                    column_mapping : Array({old_expr: String, new_name: String}),
                    existing_indexes_sql : Array(String)) : Nil
          rebuild_table = "#{table}#{REBUILD_SUFFIX}"

          # 1. Create the rebuild table with new shape.
          io = IO::Memory.new
          io << "CREATE TABLE " << adapter.quote_ident(rebuild_table) << " (\n"
          parts = (new_columns_sql + new_constraints_sql).map { |part| "  #{part}" }
          io << parts.join(",\n") << "\n)"
          executor.exec(io.to_s)

          # 2. Copy data.
          new_cols = column_mapping.map { |mapping| adapter.quote_ident(mapping[:new_name]) }.join(", ")
          old_exprs = column_mapping.map { |mapping| mapping[:old_expr] }.join(", ")
          executor.exec(
            "INSERT INTO #{adapter.quote_ident(rebuild_table)} (#{new_cols}) " \
            "SELECT #{old_exprs} FROM #{adapter.quote_ident(table)}"
          )

          sequence = sequence_value(executor, table)

          # 3. Drop the old table. Indexes on it are dropped automatically.
          executor.exec("DROP TABLE #{adapter.quote_ident(table)}")

          # 4. Rename the rebuild table.
          executor.exec(
            "ALTER TABLE #{adapter.quote_ident(rebuild_table)} RENAME TO #{adapter.quote_ident(table)}"
          )

          # Copying rows sets the sequence to the highest id still present. Keep the
          # old value, so that ids of deleted rows are not used again.
          if sequence
            executor.exec("DELETE FROM sqlite_sequence WHERE name = ?", table)
            executor.exec("INSERT INTO sqlite_sequence (name, seq) VALUES (?, ?)", table, sequence)
          end

          # 5. Re-create indexes and triggers.
          existing_indexes_sql.each do |sql|
            executor.exec(sql)
          end
        end

        # The AUTOINCREMENT high-water mark, or nil if the table has none.
        private def sequence_value(executor, table : String) : Int64?
          # SQLite creates sqlite_sequence with the first AUTOINCREMENT table.
          exists = executor.query_one?(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'sqlite_sequence'", as: Int64)
          return if exists.nil?
          executor.query_one?("SELECT seq FROM sqlite_sequence WHERE name = ?", table, as: Int64)
        end

        # Capture the CREATE statement of each non-PK index and each trigger of the
        # table from sqlite_master so we can re-issue them after the rebuild.
        # Search indexes depend on their triggers (ADR-0018).
        def capture_index_statements(executor : Prostore::Adapter::Base::Executor,
                                     table : String) : Array(String)
          stmts = [] of String
          executor.query_each(
            "SELECT sql FROM sqlite_master WHERE type IN ('index', 'trigger') AND tbl_name = ? " \
            "AND sql IS NOT NULL ORDER BY type",
            table
          ) do |rs|
            stmts << rs.read(String)
          end
          stmts
        end
      end
    end
  end
end
