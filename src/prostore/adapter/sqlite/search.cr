require "../base"
require "./ddl"

module Prostore
  module Adapter
    module SQLite
      # Full-text indexes on SQLite (ADR-0018): an FTS5 table named like the
      # index that stores only the index (`content=` the model's table), plus
      # three triggers that keep it current for every writer.
      module Search
        extend self

        TRIGGER_SUFFIXES = {"_ai", "_ad", "_au"}

        # Tables FTS5 creates next to `<name>`.
        SHADOW_SUFFIXES = {"_data", "_idx", "_content", "_docsize", "_config"}

        def create(executor : Prostore::Adapter::Base::Executor, table : String, index : Schema::Index) : Nil
          # Leftovers of an index that was partly removed, e.g. a lost trigger.
          drop(executor, index.name) if owned_by?(executor, index.name, table)
          statements(table, primary_key(executor, table), index).each { |sql| executor.exec(sql) }
        end

        def drop(executor : Prostore::Adapter::Base::Executor, name : String) : Nil
          TRIGGER_SUFFIXES.each { |suffix| executor.exec("DROP TRIGGER IF EXISTS #{q(name + suffix)}") }
          executor.exec("DROP TABLE IF EXISTS #{q(name)}")
        end

        def statements(table : String, pk : String, index : Schema::Index) : Array(String)
          fts = q(index.name)
          columns = index.columns.map { |col| q(col) }
          list = columns.join(", ")
          old_values = columns.join(", ") { |col| "old.#{col}" }
          new_values = columns.join(", ") { |col| "new.#{col}" }
          watched = [q(pk)] + columns
          changed = watched.join(" OR ") { |col| "old.#{col} IS NOT new.#{col}" }
          insert = "INSERT INTO #{fts}(rowid, #{list}) VALUES (new.#{q(pk)}, #{new_values});"
          delete = "INSERT INTO #{fts}(#{fts}, rowid, #{list}) VALUES ('delete', old.#{q(pk)}, #{old_values});"

          [
            "CREATE VIRTUAL TABLE #{fts} USING fts5(#{list}, #{content_option(table)}, " \
            "content_rowid=#{DDL.quote_string(pk)}, tokenize=#{DDL.quote_string(tokenizer(index.language))})",
            "CREATE TRIGGER #{q(index.name + "_ai")} AFTER INSERT ON #{q(table)} BEGIN #{insert} END",
            "CREATE TRIGGER #{q(index.name + "_ad")} AFTER DELETE ON #{q(table)} BEGIN #{delete} END",
            # `save` writes every column, so skip rows whose text is unchanged.
            "CREATE TRIGGER #{q(index.name + "_au")} AFTER UPDATE OF #{watched.join(", ")} ON #{q(table)} " \
            "WHEN #{changed} BEGIN #{delete} #{insert} END",
            "INSERT INTO #{fts}(#{fts}) VALUES ('rebuild')",
          ]
        end

        # Names of the complete search indexes of `table`. One that lost its FTS
        # table or a trigger is left out, so drift detection recreates it.
        def live_names(executor : Prostore::Adapter::Base::Executor, table : String) : Array(String)
          triggers = Set(String).new
          executor.query_each("SELECT name FROM sqlite_master WHERE type = 'trigger' AND tbl_name = ?", table) do |rs|
            triggers << rs.read(String)
          end
          names = [] of String
          executor.query_each("SELECT name FROM sqlite_master WHERE type = 'table' AND sql LIKE 'CREATE VIRTUAL TABLE%'") do |rs|
            names << rs.read(String)
          end
          names.select { |name| TRIGGER_SUFFIXES.all? { |suffix| triggers.includes?(name + suffix) } }
        end

        private def owned_by?(executor, name : String, table : String) : Bool
          sql = executor.query_one?(
            "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?", name, as: String?)
          return false if sql.nil?
          sql.starts_with?("CREATE VIRTUAL TABLE") && sql.includes?(content_option(table))
        end

        private def content_option(table : String) : String
          "content=#{DDL.quote_string(table)}"
        end

        private def primary_key(executor, table : String) : String
          executor.query_one?("SELECT name FROM pragma_table_info(?) WHERE pk = 1", table, as: String) ||
            raise Prostore::MigrationError.new("Search index on #{table} requires a primary key")
        end

        # FTS5 has a stemmer for English only; other languages match whole words.
        # Accents stay significant, as on PostgreSQL.
        private def tokenizer(language : String?) : String
          base = "unicode61 remove_diacritics 0"
          language == "english" ? "porter #{base}" : base
        end

        private def q(name : String) : String
          DDL.quote_ident(name)
        end
      end
    end
  end
end
