require "http/params"
require "http/status"
require "json"
require "../browse/browser"
require "../drift/detector"

module Prostore
  module Web
    # The JSON endpoints of the web interface. The handler has already checked the
    # login.
    #
    # All values are texts or null, because JavaScript would round large integers.
    # Everything that names a table or row is a query parameter: `t` is the table,
    # and `k` is repeated for each column of the key.
    class Api
      PAGE_SIZE = 50

      # How many records one request can delete. SQLite limits the depth of a
      # condition to 1000.
      MAX_DELETE = 500

      # Longer values are cut in lists.
      MAX_CELL = 200

      # How long the structure of the database is remembered.
      SCHEMA_TTL = 5.seconds

      # Preferred columns to describe a row with.
      LABELS = %w[name title label subject email username slug description]

      # Answered with `status` and, for wrong input, a message for each field.
      class Failure < Exception
        getter status : HTTP::Status
        getter fields : Hash(String, String)?

        def initialize(message : String, @status = HTTP::Status::BAD_REQUEST, @fields = nil)
          super(message)
        end
      end

      private record Table,
        live : Adapter::LiveTable,
        types : Hash(String, String),
        enums : Hash(String, Browse::EnumColumn),
        search : Array(Schema::Index) do
        def key : Array(String)
          live.columns.select(&.primary).map(&.name)
        end

        def column?(name : String) : Adapter::LiveColumn?
          live.columns.find { |column| column.name == name }
        end

        def searchable : Array(String)
          live.columns.select { |column| Browse::ColumnTypes.searchable_text?(types[column.name]?, column.type_text) }.map(&.name)
        end

        def label : String?
          texts = searchable
          LABELS.find { |name| texts.includes?(name) } || texts.first?
        end
      end

      # A foreign key with the referenced columns written out.
      private record Reference, table : String, columns : Array(String), target : String, target_columns : Array(String)

      @schema : Hash(String, Table)?
      @schema_until = Time.instant

      def initialize(@connection : -> Connection, @read_only : Bool)
        @lock = Mutex.new
      end

      def call(method : String, endpoint : String, params : HTTP::Params, body : Hash(String, JSON::Any)?) : String?
        case {method, endpoint}
        when {"GET", "tables"}  then tables
        when {"GET", "table"}   then describe(*table(params))
        when {"GET", "count"}   then count(params)
        when {"GET", "rows"}    then rows(params)
        when {"GET", "row"}     then row(params)
        when {"GET", "status"}  then status
        when {"POST", "row"}    then insert(params, body)
        when {"PATCH", "row"}   then update(params, body)
        when {"DELETE", "row"}  then delete(params)
        when {"POST", "delete"} then delete_all(params, body)
        else
          raise Failure.new("There is no #{method} #{endpoint}", HTTP::Status::NOT_FOUND)
        end
      end

      private def browser : Browse::Browser
        Browse::Browser.new(@connection.call)
      end

      # ---- structure --------------------------------------------------------

      private def schema : Hash(String, Table)
        @lock.synchronize do
          known = @schema
          return known if known && @schema_until > Time.instant
          source = browser
          loaded = source.tables.to_h do |name|
            {name, Table.new(source.schema(name), source.portable_types(name), source.enum_columns(name), source.search_indexes(name))}
          end
          @schema_until = Time.instant + SCHEMA_TTL
          @schema = loaded
        end
      end

      private def table(params) : {String, Table}
        name = params["t"]? || ""
        found = schema[name]? || raise Failure.new("There is no table #{name}", HTTP::Status::NOT_FOUND)
        {name, found}
      end

      # prostore's own tables. Changing them by hand breaks migrations.
      private def system?(name : String) : Bool
        name.starts_with?("prostore_")
      end

      private def references(name : String, table : Table) : Array(Reference)
        table.live.foreign_keys.compact_map do |fk|
          target = schema[fk.references_table]? || next
          columns = fk.references_columns.empty? ? target.key : fk.references_columns
          next if columns.size != fk.columns.size
          Reference.new(name, fk.columns, fk.references_table, columns)
        end
      end

      private def incoming(name : String) : Array(Reference)
        schema.flat_map { |other, table| references(other, table) }.select(&.target.==(name))
      end

      private def tables : String
        schema.map do |name, table|
          {name: name, system: system?(name), columns: table.live.columns.size, managed: !table.types.empty?}
        end.to_json
      end

      private def describe(name : String, table : Table) : String
        JSON.build do |json|
          json.object do
            json.field "name", name
            json.field "key", table.key
            json.field "label", table.label
            json.field "searchable", table.searchable
            json.field "searchIndexes", table.search.map { |index| {name: index.name, columns: index.columns} }
            json.field "writable", !@read_only && !system?(name)
            json.field "columns" do
              json.array { table.live.columns.each { |column| describe_column(json, table, column) } }
            end
            json.field "references", references(name, table)
              .map { |ref| {columns: ref.columns, table: ref.target, targetColumns: ref.target_columns, targetKey: schema[ref.target].key} }
            json.field "referencedBy", incoming(name)
              .map { |ref| {table: ref.table, columns: ref.columns, targetColumns: ref.target_columns, writable: !@read_only && !system?(ref.table)} }
          end
        end
      end

      private def describe_column(json : JSON::Builder, table : Table, column : Adapter::LiveColumn) : Nil
        info = table.enums[column.name]?
        portable = table.types[column.name]?
        json.object do
          json.field "name", column.name
          json.field "type", portable || column.type_text.downcase
          json.field "kind", kind(portable, column.type_text, info)
          json.field "nullable", column.nullable
          json.field "primary", column.primary
          json.field "automatic", column.auto_increment || (column.primary && column.type_text == "INTEGER" && table.key.size == 1)
          json.field "default", column.default_text.try { |text| text unless text.compare("null", case_insensitive: true).zero? }
          if info
            json.field "members", info.members
              .map { |member| {name: member.name, value: member.value.to_s, wire: portable == "enum_int" ? member.value.to_s : member.wire_name} }
          end
        end
      end

      # Which editor the page uses.
      private def kind(portable : String?, type : String, info : Browse::EnumColumn?) : String
        return info.is_flags ? "flags" : "enum" if info
        return "string" if Browse::Values.text?(portable, type)
        {% begin %}
          case
          {% for name in %w[binary bool int float decimal time json uuid] %}
          when Browse::ColumnTypes.{{ name.id }}?(portable, type) then {{ name }}
          {% end %}
          else "string"
          end
        {% end %}
      end

      # ---- reading ----------------------------------------------------------

      # `fc` names a column to filter by and `fv` its value. A column in `fn` has
      # to be NULL.
      private def match(params, table : Table) : Hash(String, String?)
        columns = params.fetch_all("fc")
        values = params.fetch_all("fv")
        raise Failure.new("Each fc needs an fv") if columns.size != values.size
        match = {} of String => String?
        columns.zip(values) { |name, value| match[known_column(table, name)] = value }
        params.fetch_all("fn").each { |name| match[known_column(table, name)] = nil }
        match
      end

      private def known_column(table : Table, name : String) : String
        table.column?(name) ? name : raise Failure.new("There is no column #{name}")
      end

      # `q` is searched in all texts, or with the full-text index `index`.
      private def filter(params, table : Table) : Browse::Filter?
        term = params["q"]?.presence || return
        index = params["index"]?.presence.try do |name|
          table.search.find(&.name.==(name)) || raise Failure.new("There is no search index #{name}")
        end
        Browse::Filter.new(term, table.searchable, index)
      end

      private def sort(params, table : Table) : Browse::Sort?
        params["sort"]?.presence.try { |column| Browse::Sort.new(known_column(table, column), params["dir"]? == "desc") }
      end

      # Writes the rows that `rows` shows, but all of them, as CSV. NULL is an empty
      # field and an empty text is `""`.
      def export(params : HTTP::Params, response : HTTP::Server::Response) : Nil
        name, table = table(params)
        header = ->(columns : Array(String)) do
          response.content_type = "text/csv; charset=utf-8"
          response.headers["Content-Disposition"] = Api.attachment("#{name}.csv")
          csv_row(response, columns)
        end
        browser.each_row(name, filter(params, table), sort(params, table), match(params, table), header: header) { |row| csv_row(response, row) }
      end

      def self.attachment(name : String) : String
        "attachment; filename=\"#{name.gsub(/[^A-Za-z0-9._-]/, "_")}\"; filename*=UTF-8''#{URI.encode_path_segment(name)}"
      end

      private def csv_row(io : IO, values : Array) : Nil
        values.each_with_index do |value, index|
          io << ',' if index > 0
          next if value.nil?
          text = value.scrub
          if text.empty? || text.matches?(/[",\r\n]|\A\s|\s\z/)
            io << '"' << text.gsub('"', %("")) << '"'
          else
            io << text
          end
        end
        io << "\r\n"
      end

      private def count(params) : String
        name, table = table(params)
        {count: browser.count(name, filter(params, table), match(params, table))}.to_json
      end

      private def rows(params) : String
        name, table = table(params)
        page = (params["page"]?.try(&.to_i?) || 1).clamp(1, Int32::MAX // PAGE_SIZE)
        filter, sort, match = filter(params, table), sort(params, table), match(params, table)
        source = browser
        total = source.count(name, filter, match)
        columns, rows = source.fetch_rows(name, PAGE_SIZE, (page - 1) * PAGE_SIZE, filter, sort, match)
        key = table.key.compact_map { |column| columns.index(column) }
        labels = references(name, table).map { |reference| labels_in_list(reference, columns, rows) }

        JSON.build do |json|
          json.object do
            json.field "total", total
            json.field "page", page
            json.field "pageSize", PAGE_SIZE
            json.field "columns", columns
            # For each reference, what the referenced rows are called, by key.
            json.field "labels", labels
            json.field "rows" do
              json.array { rows.each { |row| row_in_list(json, row, key) } }
            end
          end
        end
      end

      private def labels_in_list(reference : Reference, columns : Array(String), rows : Array(Browse::Row)) : Hash(String, String)?
        return unless reference.columns.size == 1
        label = schema[reference.target].label || return
        index = columns.index(reference.columns.first) || return
        values = rows.compact_map(&.[index]).uniq!
        browser.labels(reference.target, reference.target_columns.first, values, label)
          .compact_map { |key, text| short(text).try { |shown| {key.scrub, shown} } }.to_h
      end

      private def row_in_list(json : JSON::Builder, row : Browse::Row, key : Array(Int32)) : Nil
        json.object do
          # Needed in full to address the row.
          values = key.map { |index| row[index]?.try(&.scrub) }
          json.field "key", values.empty? || values.any?(Nil) ? nil : values
          json.field "cells" do
            json.array do
              row.each do |value|
                if value && value.size > MAX_CELL
                  json.object { json.field "cut", value[0, MAX_CELL].scrub }
                else
                  value.try(&.scrub).to_json(json)
                end
              end
            end
          end
        end
      end

      private def key(params, table : Table) : Hash(String, String)
        key(params.fetch_all("k"), table)
      end

      private def key(values : Array(String), table : Table) : Hash(String, String)
        raise Failure.new("The table has no primary key") if table.key.empty?
        raise Failure.new("The key is (#{table.key.join(", ")})") if values.size != table.key.size
        table.key.zip(values).to_h
      end

      private def row(params) : String
        name, table = table(params)
        found = browser.find(name, key(params, table)) ||
                raise Failure.new("There is no such record in #{name}", HTTP::Status::NOT_FOUND)
        {
          values: found.transform_values(&.try(&.scrub)),
          label:  table.label.try { |column| short(found[column]?) },
          labels: references(name, table).map { |reference| reference_label(reference, found) },
        }.to_json
      end

      # What the referenced row is called, to show it next to its key.
      private def reference_label(reference : Reference, row : Hash(String, String?)) : String?
        target = schema[reference.target]
        label = target.label || return
        match = {} of String => String?
        reference.columns.zip(reference.target_columns) { |column, other| match[other] = row[column]? || return }
        columns, rows = browser.fetch_rows(reference.target, 1, 0, match: match)
        index = columns.index(label)
        index && short(rows.first?.try(&.[index]))
      end

      private def short(text : String?) : String?
        text.try { |value| value.scrub.gsub(/\s+/, " ").strip[0, 80] }.presence
      end

      # ---- writing ----------------------------------------------------------

      private def writable_table(params) : {String, Table}
        raise Failure.new("Changes are turned off", HTTP::Status::FORBIDDEN) if @read_only
        name, table = table(params)
        raise Failure.new("#{name} belongs to prostore and cannot be changed here", HTTP::Status::FORBIDDEN) if system?(name)
        {name, table}
      end

      private def insert(params, body) : String
        name, table = writable_table(params)
        {key: browser.insert(name, values(table, body))}.to_json
      end

      private def update(params, body) : String?
        name, table = writable_table(params)
        values = values(table, body)
        if column = table.key.find { |candidate| values.has_key?(candidate) }
          raise invalid({column => "the key of a record cannot be changed"})
        end
        browser.update(name, key(params, table), values)
        nil
      end

      private def delete(params) : String?
        name, table = writable_table(params)
        browser.delete(name, key(params, table))
        nil
      end

      # Deletes the records with the `keys`, or none if there is an error. Those
      # that are already gone are not counted.
      private def delete_all(params, body) : String
        name, table = writable_table(params)
        input = body.try(&.["keys"]?).try(&.as_a?) || raise Failure.new("The keys are missing")
        raise Failure.new("Only #{MAX_DELETE} records can be deleted at once") if input.size > MAX_DELETE
        keys = input.map do |item|
          values = item.as_a?.try(&.map { |part| part.as_s? || raise Failure.new("A key has to be a list of strings") })
          key(values || raise(Failure.new("A key has to be a list of strings")), table)
        end
        {deleted: browser.delete_all(name, keys)}.to_json
      end

      private def values(table : Table, body : Hash(String, JSON::Any)?) : Hash(String, ::DB::Any)
        input = body.try(&.["values"]?).try(&.as_h?) || raise Failure.new("The values are missing")
        errors = {} of String => String
        result = {} of String => ::DB::Any
        input.each do |name, value|
          column = table.column?(name) || raise Failure.new("There is no column #{name}")
          text = value.raw
          raise Failure.new("#{name} has to be a string or null") unless text.is_a?(String?)
          result[name] = Browse::Values.convert(text, column, table.types[name]?, table.enums[name]?)
        rescue ex : Browse::Values::Invalid
          errors[name] = ex.message.to_s
        end
        raise invalid(errors) unless errors.empty?
        result
      end

      private def invalid(errors : Hash(String, String)) : Failure
        Failure.new("Some values are not valid", HTTP::Status::UNPROCESSABLE_ENTITY, errors)
      end

      # ---- status -----------------------------------------------------------

      private def status : String
        return {managed: false}.to_json unless schema.has_key?(Migration::Bookkeeping::MIGRATION_TABLE)
        connection = @connection.call
        connection.with_connection do |db_conn|
          {managed: true, version: Prostore::VERSION, migrations: migrations(connection.adapter, db_conn), drift: drift(connection.adapter, db_conn)}
        end.to_json
      end

      # The latest ones first.
      private def migrations(adapter, db_conn)
        migrations = [] of {Int64, String, String?, String?, String?, String?}
        db_conn.query_each(
          "SELECT id, status, started_at, completed_at, claimed_by, error " \
          "FROM #{adapter.quote_ident(Migration::Bookkeeping::MIGRATION_TABLE)} ORDER BY id DESC LIMIT 50") do |rs|
          migrations << {rs.read(Int64), rs.read(String), rs.read(String?), rs.read(String?), rs.read(String?), rs.read(String?)}
        end
        migrations.map do |(id, status, started, completed, claimed_by, error)|
          steps = [] of NamedTuple(kind: String, status: String)
          db_conn.query_each(
            "SELECT kind, status FROM #{adapter.quote_ident(Migration::Bookkeeping::MIGRATION_STEP_TABLE)} " \
            "WHERE migration_id = #{adapter.placeholder(1)} ORDER BY ordinal", id) do |rs|
            steps << {kind: rs.read(String), status: rs.read(String)}
          end
          {id: id.to_s, status: status, started: started, completed: completed, claimedBy: claimed_by, error: error, steps: steps}
        end
      end

      private def drift(adapter, db_conn)
        report = Drift::Detector.detect(adapter, db_conn, Drift::SchemaTable.all(adapter, db_conn))
        {error: nil, repairs: report.ops.map { |op| describe_repair(op) }}
      rescue ex : Prostore::DriftError
        {error: ex.message, repairs: [] of String}
      end

      private def describe_repair(op : Diff::Operation::Any) : String
        case op
        when Diff::Operation::RenameField    then "Rename column #{op.table_name}.#{op.from_name} back to #{op.to_name}"
        when Diff::Operation::RenameIndex    then "Rename index #{op.from_name} back to #{op.to_name}"
        when Diff::Operation::AddIndex       then "Create index #{op.index.name} on #{op.table_name}"
        when Diff::Operation::AddForeignKey  then "Create foreign key #{op.foreign_key.name} on #{op.table_name}"
        when Diff::Operation::DropForeignKey then "Drop foreign key #{op.current_name} on #{op.table_name}"
        else                                      op.class.name.split("::").last
        end
      end
    end
  end
end
