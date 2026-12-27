require "db"
require "../connection"
require "../adapter/live_state"
require "../migration/bookkeeping"
require "../drift/schema_table"
require "../schema/enum_member"
require "./column_types"
require "./values"

module Prostore
  module Browse
    # All row values are returned as String? (nil preserved, binary as
    # hex, everything else stringified). This sidesteps the PG vs SQLite DB::Any union mismatch and
    # is perfectly fine for a user interface.
    alias RowVal = String?
    alias Row = Array(RowVal)

    # A WHERE-fragment built from a search term applied across one or more
    # text columns: `col1 LIKE '%term%' OR col2 LIKE '%term%' OR …`.
    # Held as plain values so Browser can compose them into both COUNT and
    # SELECT statements while still using parameterised placeholders.
    # Rows that contain `term` in one of `columns`, or that `index` finds with a
    # full-text search (ADR-0018).
    record Filter, term : String, columns : Array(String), index : Schema::Index? = nil

    # Sort rows by one column, then by the key.
    record Sort, column : String, descending : Bool = false

    # A row does not exist (any more).
    class NotFound < Prostore::Error
    end

    # Reads and writes rows of any table, managed by prostore or not. Used by the
    # terminal and the web interface.
    class Browser
      def initialize(@conn : Connection)
      end

      def tables : Array(String)
        @conn.adapter.introspect_table_names
      end

      def schema(table : String) : Adapter::LiveTable
        @conn.adapter.introspect_table(table)
      end

      def count(table : String, filter : Filter? = nil,
                match : Hash(String, String?)? = nil) : Int64
        selection = selection(table, filter, match)
        sql = "SELECT COUNT(*) FROM #{@conn.adapter.quote_ident(table)}#{selection.sql}"
        @conn.scalar(sql, args: selection.args).as(Int64)
      end

      # Returns column names and rows. Values are String or nil. The best matches of
      # a full-text search come first, unless there is a `sort`.
      def fetch_rows(table : String, limit : Int32, offset : Int32,
                     filter : Filter? = nil, sort : Sort? = nil,
                     match : Hash(String, String?)? = nil) : Tuple(Array(String), Array(Row))
        sql, args = select_rows(table, filter, sort, match)
        sql += " LIMIT #{@conn.adapter.placeholder(args.size + 1)} OFFSET #{@conn.adapter.placeholder(args.size + 2)}"
        args += [limit.as(::DB::Any), offset.as(::DB::Any)]

        col_names = [] of String
        rows = [] of Row
        read_rows(sql, args, ->(names : Array(String)) { col_names = names; nil }) { |row| rows << row }
        {col_names, rows}
      end

      # Yields all rows, without keeping them in memory. `header` is called first,
      # with the names of the columns.
      def each_row(table : String, filter : Filter? = nil, sort : Sort? = nil,
                   match : Hash(String, String?)? = nil, *, header : Array(String) -> Nil, & : Row ->) : Nil
        sql, args = select_rows(table, filter, sort, match)
        read_rows(sql, args, header) { |row| yield row }
      end

      private def select_rows(table, filter, sort, match) : {String, Array(::DB::Any)}
        selection = selection(table, filter, match)
        order = selection.order if sort.nil?
        order = order ? " ORDER BY #{order}" : order_clause(table, sort)
        quoted = @conn.adapter.quote_ident(table)
        {"SELECT #{quoted}.* FROM #{quoted}#{selection.sql}#{order}", selection.args}
      end

      private def read_rows(sql : String, args : Array(::DB::Any), header : Array(String) -> Nil, & : Row ->) : Nil
        @conn.with_connection do |db_conn|
          db_conn.query(sql, args: args) do |rs|
            header.call(rs.column_names)
            rs.each { yield Row.new(rs.column_count) { Values.display(rs.read) } }
          end
        end
      end

      # The full-text indexes of a table that prostore manages.
      def search_indexes(table : String) : Array(Schema::Index)
        return [] of Schema::Index unless pk_col(table)
        @conn.with_connection do |db_conn|
          Drift::SchemaTable.for_table(@conn.adapter, db_conn, table)
            .select { |row| row.kind == Drift::SchemaTable::KIND_INDEX && row.index_kind == "search" }.map(&.to_index)
        end
      rescue
        [] of Schema::Index
      end

      # The values of `label` in the rows whose `column` is one of `values`, by the
      # value of `column`.
      def labels(table : String, column : String, values : Array(String), label : String) : Hash(String, String)
        result = {} of String => String
        return result if values.empty?
        adapter = @conn.adapter
        type = schema(table).columns.find(&.name.==(column)).try(&.type_text) || ""
        portable = portable_types(table)[column]?
        args = values.map { |text| Values.key(text, portable, type).as(::DB::Any) }
        placeholders = args.map_with_index { |_, index| adapter.placeholder(index + 1) }.join(", ")
        sql = "SELECT #{adapter.quote_ident(column)}, #{adapter.quote_ident(label)} FROM #{adapter.quote_ident(table)} " \
              "WHERE #{adapter.quote_ident(column)} IN (#{placeholders})"
        @conn.with_connection do |db_conn|
          db_conn.query_each(sql, args: args) do |rs|
            key, text = Values.display(rs.read), Values.display(rs.read)
            result[key] = text if key && text
          end
        end
        result
      end

      # Without an order, pages can repeat or skip rows.
      private def order_clause(table : String, sort : Sort?) : String?
        columns = key_columns(table)
        terms = columns.map { |name| @conn.adapter.quote_ident(name) }
        if terms.empty? && (position = @conn.adapter.row_position)
          terms << position
        end
        if sort
          terms.unshift("#{@conn.adapter.quote_ident(sort.column)}#{" DESC" if sort.descending}")
        end
        " ORDER BY #{terms.join(", ")}" unless terms.empty?
      end

      # Fetch a single row by its primary key value.
      def fetch_row(table : String, pk_col : String, pk_val : String) : Hash(String, RowVal)?
        qt = @conn.adapter.quote_ident(table)
        qpk = @conn.adapter.quote_ident(pk_col)
        ph = @conn.adapter.placeholder(1)
        sql = "SELECT * FROM #{qt} WHERE #{qpk} = #{ph} LIMIT 1"
        result = nil.as(Hash(String, RowVal)?)

        @conn.with_connection do |db_conn|
          db_conn.query(sql, pk_val) do |rs|
            names = rs.column_names
            rs.each do
              row = {} of String => RowVal
              names.each do |name|
                v = rs.read
                row[name] = Values.display(v)
              end
              result = row
            end
          end
        end

        result
      end

      # Values are strings, `Bytes` for binary columns, or nil.
      # `data` values may be nil to bind explicit NULL.  Columns the caller
      # wants the database default for should simply be omitted from `data`.
      def insert_row(table : String, data : Hash) : Nil
        return if data.empty?
        qt = @conn.adapter.quote_ident(table)
        cols = data.keys.map { |k| @conn.adapter.quote_ident(k) }.join(", ")
        phs = (1..data.size).map { |idx| @conn.adapter.placeholder(idx) }.join(", ")
        sql = "INSERT INTO #{qt} (#{cols}) VALUES (#{phs})"
        @conn.exec(sql, args: data.values.map(&.as(::DB::Any)))
      end

      def update_cell(table : String, pk_col : String, pk_val : String,
                      column : String, value : (String | Bytes)?) : Nil
        qt = @conn.adapter.quote_ident(table)
        qcol = @conn.adapter.quote_ident(column)
        qpk = @conn.adapter.quote_ident(pk_col)
        ph1 = @conn.adapter.placeholder(1)
        ph2 = @conn.adapter.placeholder(2)
        sql = "UPDATE #{qt} SET #{qcol} = #{ph1} WHERE #{qpk} = #{ph2}"
        @conn.exec(sql, args: [value.as(::DB::Any), pk_val.as(::DB::Any)])
      end

      # Write several columns of one row in a single statement.
      def update_row(table : String, pk_col : String, pk_val : String,
                     data : Hash) : Nil
        return if data.empty?
        sets = data.keys.map_with_index(1) do |col, idx|
          "#{@conn.adapter.quote_ident(col)} = #{@conn.adapter.placeholder(idx)}"
        end
        sql = "UPDATE #{@conn.adapter.quote_ident(table)} SET #{sets.join(", ")} " \
              "WHERE #{@conn.adapter.quote_ident(pk_col)} = #{@conn.adapter.placeholder(data.size + 1)}"
        @conn.exec(sql, args: data.values.map(&.as(::DB::Any)) << pk_val.as(::DB::Any))
      end

      def delete_row(table : String, pk_col : String, pk_val : String) : Nil
        qt = @conn.adapter.quote_ident(table)
        qpk = @conn.adapter.quote_ident(pk_col)
        ph = @conn.adapter.placeholder(1)
        sql = "DELETE FROM #{qt} WHERE #{qpk} = #{ph}"
        @conn.exec(sql, args: [pk_val])
      end

      # The primary key column, or nil if there is none or it has several columns.
      # A row cannot be told by one of several columns.
      def pk_col(table : String) : String?
        columns = key_columns(table)
        columns.first if columns.size == 1
      end

      # The columns of the primary key, in the order of the table.
      def key_columns(table : String) : Array(String)
        schema(table).columns.select(&.primary).map(&.name)
      end

      # ---- rows by complete key ---------------------------------------------
      #
      # `key` maps every key column to its text.

      def find(table : String, key : Hash(String, String)) : Hash(String, RowVal)?
        where, args = key_where(table, key)
        result = nil.as(Hash(String, RowVal)?)
        @conn.with_connection do |db_conn|
          db_conn.query_each("SELECT * FROM #{@conn.adapter.quote_ident(table)}#{where}", args: args) do |rs|
            result = rs.column_names.to_h { |name| {name, Values.display(rs.read)} }
          end
        end
        result
      end

      # Values are what `Values.convert` returns. Raises `NotFound`.
      def update(table : String, key : Hash(String, String), data : Hash(String, ::DB::Any)) : Nil
        return if data.empty?
        sets = data.keys.map_with_index(1) do |name, index|
          "#{@conn.adapter.quote_ident(name)} = #{@conn.adapter.placeholder(index)}"
        end
        where, args = key_where(table, key, offset: data.size)
        changed = @conn.exec("UPDATE #{@conn.adapter.quote_ident(table)} SET #{sets.join(", ")}#{where}", args: data.values + args)
        raise NotFound.new("The row does not exist any more") if changed.rows_affected == 0
      end

      def delete(table : String, key : Hash(String, String)) : Nil
        where, args = key_where(table, key)
        changed = @conn.exec("DELETE FROM #{@conn.adapter.quote_ident(table)}#{where}", args: args)
        raise NotFound.new("The row does not exist any more") if changed.rows_affected == 0
      end

      # Delete several rows, or none if there is an error. Returns how many there
      # were. A single statement, so that rows can reference each other.
      def delete_all(table : String, keys : Array(Hash(String, String))) : Int64
        return 0_i64 if keys.empty?
        columns = key_columns(table)
        types = portable_types(table)
        live = schema(table).columns.to_h { |column| {column.name, column.type_text} }
        args = [] of ::DB::Any
        rows = keys.map do |key|
          check_key(table, columns, key)
          clauses, values = match_clauses(key.transform_values(&.as(String?)), args.size) { |name, text| Values.key(text, types[name]?, live[name]? || "") }
          args.concat(values)
          "(#{clauses.join(" AND ")})"
        end
        @conn.exec("DELETE FROM #{@conn.adapter.quote_ident(table)} WHERE #{rows.join(" OR ")}", args: args).rows_affected
      end

      # Insert a row and return its key, which is empty for a table without one.
      def insert(table : String, data : Hash(String, ::DB::Any)) : Array(RowVal)
        quote = ->(name : String) { @conn.adapter.quote_ident(name) }
        sql = "INSERT INTO #{quote.call(table)} " +
              (data.empty? ? "DEFAULT VALUES" : "(#{data.keys.map(&quote).join(", ")}) VALUES (#{@conn.adapter.placeholders(data.size)})")
        columns = key_columns(table)
        key = [] of RowVal
        if columns.empty?
          @conn.exec(sql, args: data.values)
        else
          @conn.query_each("#{sql} RETURNING #{columns.map(&quote).join(", ")}", args: data.values) do |rs|
            columns.size.times { key << Values.display(rs.read) }
          end
        end
        key
      end

      private def key_where(table : String, key : Hash(String, String), offset : Int32 = 0) : {String, Array(::DB::Any)}
        check_key(table, key_columns(table), key)
        clauses, args = match_clauses(table, key.transform_values(&.as(String?)), offset)
        {" WHERE #{clauses.join(" AND ")}", args}
      end

      private def check_key(table : String, columns : Array(String), key : Hash(String, String)) : Nil
        return if !columns.empty? && columns.to_set == key.keys.to_set
        raise Prostore::Error.new("The key of #{table} is (#{columns.join(", ")})")
      end

      private def match_clauses(table : String, match : Hash(String, String?), offset : Int32) : {Array(String), Array(::DB::Any)}
        types = portable_types(table)
        live = schema(table).columns.to_h { |column| {column.name, column.type_text} }
        match_clauses(match, offset) { |name, text| Values.key(text, types[name]?, live[name]? || "") }
      end

      # The block converts the text to compare a column with.
      private def match_clauses(match : Hash(String, String?), offset : Int32, & : String, String -> ::DB::Any) : {Array(String), Array(::DB::Any)}
        args = [] of ::DB::Any
        clauses = match.map do |name, text|
          quoted = @conn.adapter.quote_ident(name)
          next "#{quoted} IS NULL" if text.nil?
          args << yield name, text
          "#{quoted} = #{@conn.adapter.placeholder(offset + args.size)}"
        end
        {clauses, args}
      end

      # Returns prostore portable type tags keyed by column name, read from the
      # prostore_schema bookkeeping table. Returns an empty hash if the table
      # doesn't exist (database not managed by prostore — caller should fall
      # back to SQL type_text inference).
      def portable_types(table : String) : Hash(String, String)
        result = {} of String => String
        qt = @conn.adapter.quote_ident(Migration::Bookkeeping::SCHEMA_TABLE)
        ph1 = @conn.adapter.placeholder(1)
        ph2 = @conn.adapter.placeholder(2)
        sql = "SELECT current_name, portable_type FROM #{qt} " \
              "WHERE table_name = #{ph1} AND kind = #{ph2}"
        @conn.with_connection do |db_conn|
          db_conn.query_each(sql, table, Drift::SchemaTable::KIND_COLUMN) do |rs|
            name = rs.read(String)
            pt = rs.read(String?)
            result[name] = pt if pt
          end
        end
        result
      rescue
        {} of String => String
      end

      # Returns enum metadata keyed by column name, for columns whose portable
      # type is `enum_string` or `enum_int`. Columns without enum metadata are
      # omitted. Returns an empty hash if the bookkeeping table doesn't exist
      # (database not managed by prostore). Reuses the typed `SchemaTable`
      # reader so the JSON-decoded `enum_members` array is honoured exactly
      # as written by the migration runner.
      def enum_columns(table : String) : Hash(String, EnumColumn)
        result = {} of String => EnumColumn
        @conn.with_connection do |db_conn|
          rows = Drift::SchemaTable.for_table(@conn.adapter, db_conn, table)
          rows.each do |row|
            next unless row.kind == Drift::SchemaTable::KIND_COLUMN
            members = row.enum_members
            next if members.nil?
            result[row.current_name] = EnumColumn.new(
              members: members,
              is_flags: row.enum_is_flags || false,
            )
          end
        end
        result
      rescue
        {} of String => EnumColumn
      end

      # Which rows of a table: `sql` follows its name, `order` is by relevance.
      private record Selection, sql : String, args : Array(::DB::Any), order : String? = nil

      private def selection(table : String, filter : Filter?, match : Hash(String, String?)?) : Selection
        args = [] of ::DB::Any
        clauses = [] of String
        join = order = nil
        if filter && filter.index
          found = full_text(table, filter, args)
          join, order = found.join, found.order
          found.condition.try { |condition| clauses << condition }
        elsif filter
          contains(filter, args).try { |condition| clauses << condition }
        end
        if match && !match.empty?
          more, values = filter_clauses(table, match, args.size)
          clauses.concat(more)
          args.concat(values)
        end
        where = " WHERE #{clauses.join(" AND ")}" unless clauses.empty?
        Selection.new("#{join}#{where}", args, order)
      end

      private def contains(filter : Filter, args : Array(::DB::Any)) : String?
        return if filter.term.empty? || filter.columns.empty?
        pattern = "%#{filter.term.gsub(/[\\%_]/) { |char| "\\#{char}" }}%"
        clauses = filter.columns.map do |column|
          args << pattern
          "#{@conn.adapter.quote_ident(column)} #{@conn.adapter.like_operator} " \
          "#{@conn.adapter.placeholder(args.size)} ESCAPE '\\'"
        end
        "(#{clauses.join(" OR ")})"
      end

      private def full_text(table : String, filter : Filter, args : Array(::DB::Any)) : Adapter::SearchSQL
        index = filter.index || raise Prostore::Error.new("No index to search in")
        key = pk_col(table) || raise Prostore::Error.new("#{table} needs a primary key to be searched")
        terms = Query::SearchQuery.parse(filter.term)
        # Nothing to search for finds nothing, as in `Model.search`.
        return Adapter::SearchSQL.new(condition: "1 = 0") if terms.empty?
        search = Query::AST::Search.new(index, key, terms)
        # The adapter adds each argument before it asks for the placeholder.
        @conn.adapter.render_search(table, search, args, -> { @conn.adapter.placeholder(args.size) })
      end

      # Filters come from links, with the value as it is stored, or were typed.
      private def filter_clauses(table : String, match : Hash(String, String?), offset : Int32) : {Array(String), Array(::DB::Any)}
        types, enums = portable_types(table), enum_columns(table)
        live = schema(table).columns.to_h { |column| {column.name, column} }
        match_clauses(match, offset) do |name, text|
          converted = live[name]?.try { |column| Values.convert(text, column, types[name]?, enums[name]?) }
          converted.nil? ? text : converted
        rescue Values::Invalid
          # On SQLite a column can hold it anyway. Otherwise nothing is found.
          Values.key(text, types[name]?, live[name]?.try(&.type_text) || "")
        end
      end
    end
  end
end
