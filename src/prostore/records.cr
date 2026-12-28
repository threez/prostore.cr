require "db"
require "./adapter/base"
require "./schema/enum_member"

module Prostore
  # Record-layer helpers shared by every model class.
  #
  # The `Prostore::Model.__prostore_run_backfill` macro emits a call into
  # this module to perform a chunked Crystal-lambda backfill. Splitting the
  # loop into a free function keeps the per-model macro emission small.
  module Records
    extend self

    # ---- Type coercion at the model boundary ------------------------------
    #
    # UUID, BigDecimal, JSON::Any, and Array(T) are stored as String at the
    # crystal-db layer (the column type is still backend-native — UUID,
    # NUMERIC, JSONB, etc. — but the wire format is always String). The
    # macro-emitted `save` method routes each value through this dispatcher
    # to convert it to a `DB::Any`-compatible form.

    # Coerce values from application types to DB::Any-compatible wire form.
    # Method overloads dispatch on Crystal's static type at the call site
    # (the macro-emitted `save` knows each ivar's declared type), so each
    # overload sees a precisely-typed value.

    # Scalar coercion: UUID, BigDecimal, JSON::Any → String. Primitives
    # already fitting DB::Any pass through.
    alias CoerceScalar = ::UUID | ::BigDecimal | ::JSON::Any | ::DB::Any

    def coerce_for_write(value : CoerceScalar, portable_type : String) : ::DB::Any
      return if value.nil?
      case value
      when ::UUID
        value.to_s.as(::DB::Any)
      when ::BigDecimal
        value.to_s.as(::DB::Any)
      when ::JSON::Any
        value.to_json.as(::DB::Any)
      else
        value.as(::DB::Any)
      end
    end

    # Array coercion: JSON-encode the array. Crystal generics require a
    # `forall` overload because `Array(T)` can't appear in a regular union.
    def coerce_for_write(value : ::Array(T)?, portable_type : String) : ::DB::Any forall T
      value.nil? ? nil : value.to_json.as(::DB::Any)
    end

    # Enum coercion (ADR-0016, ADR-0017). Dispatches on the portable tag:
    # `enum_int` stores the underlying integer (`Int64`-promoted),
    # `enum_string` stores the wire form derived from the source-level name
    # via the field's `naming:` algorithm (defaults to `:as_declared`,
    # which preserves the PascalCase Crystal identifier verbatim). The
    # reverse trip lives in the macro-emitted `___assign_from_rs`.
    def coerce_for_write(value : ::Enum?, portable_type : String,
                         naming : ::Symbol = :as_declared) : ::DB::Any
      return if value.nil?
      case portable_type
      when "enum_int" then value.value.to_i64.as(::DB::Any)
      else                 ::Prostore::Schema::NameConversion.apply(value.to_s, naming).as(::DB::Any)
      end
    end

    # ---- Comparisons for `save` (ADR-0022) ---------------------------------

    # Whether the stored value of a field is still current.
    def same?(stored, current) : Bool
      stored == current
    end

    # `==` takes 0.0 and -0.0 for the same.
    def same?(stored : ::Float, current : ::Float) : Bool
      stored == current && stored.sign_bit == current.sign_bit
    end

    # The database may format JSON differently, so a different text is parsed
    # before it counts as a change.
    def same_json?(stored : String?, current : String?) : Bool
      return true if stored == current
      return false if stored.nil? || current.nil?
      ::JSON.parse(stored).to_json == current
    end

    # ---- Defaults given as enum members or wire names ----------------------

    # The SQL literal for `default: Color::Red`.
    def enum_default_sql(value : ::Enum, portable_type : String, naming : Symbol) : String
      wire = coerce_for_write(value, portable_type, naming)
      wire.is_a?(String) ? "'#{wire.gsub("'", "''")}'" : wire.to_s
    end

    # The member that is stored as `wire`, for `default: "red"`.
    def enum_from_wire(type : T.class, wire : String, naming : Symbol) : T forall T
      T.values.find { |member| ::Prostore::Schema::NameConversion.apply(member.to_s, naming) == wire } ||
        raise ::Prostore::Error.new("no #{T} member is stored as #{wire.inspect}")
    end

    # ---- The text of decimals (ADR-0015) -----------------------------------

    # SQLite compares decimals as text, so equal values need the same text. That
    # is what `save` writes, the text of `BigDecimal#to_s`: `10.0`, not `10` or
    # `10.00`. Nil if *text* is not a number.
    def decimal_text(text : String) : String?
      ::BigDecimal.new(text).to_s
    rescue ::InvalidBigDecimalException | ArgumentError | OverflowError
      nil
    end

    # A literal SQLite stores with the text of `decimal_text`. It has at most 15
    # digits, which a floating-point number keeps.
    private EXACT_DECIMAL = /\A-?(?=[\d.]{3,16}\z)(?:0\.0{0,3}[1-9]\d*|[1-9]\d*\.\d+)\z/

    # The SQL of a `default:` or `backfill:` of a decimal field. Only a literal
    # is changed, and only if SQLite would store another text than `save`.
    def decimal_default_sql(sql : String?) : String?
      return if sql.nil?
      text = sql.lchop('\'').rchop('\'') if sql.starts_with?('\'') && sql.ends_with?('\'')
      canonical = decimal_text(text || sql)
      return sql if canonical.nil? || canonical == text || (canonical == sql && sql.matches?(EXACT_DECIMAL))
      "'#{canonical}'"
    end

    # Give the decimals of a SQLite column the text that `save` writes. Returns
    # the number of changed rows. Text that is not a number stays as it is.
    def normalize_decimals(adapter : Adapter::Base, executor : Adapter::Base::Executor, table : String, column : String,
                           chunk_size : Int32 = DEFAULT_CHUNK_SIZE) : Int64
      table_quoted, column_quoted = adapter.quote_ident(table), adapter.quote_ident(column)
      changed = 0_i64
      last = nil.as(Int64?)
      loop do
        first = nil.as(Int64?)
        size = 0
        texts = Set(String).new
        args = [] of ::DB::Any
        args << last if last
        args << chunk_size
        executor.query_each(
          "SELECT rowid, CAST(#{column_quoted} AS TEXT) FROM #{table_quoted} WHERE #{column_quoted} IS NOT NULL " \
          "#{"AND rowid > ? " if last}ORDER BY rowid LIMIT ?", args: args) do |rs|
          last = rs.read(Int64)
          first ||= last
          texts << rs.read(String)
          size += 1
        end
        texts.each do |text|
          canonical = decimal_text(text)
          next if canonical.nil? || canonical == text
          changed += executor.exec(
            "UPDATE #{table_quoted} SET #{column_quoted} = ? WHERE #{column_quoted} = ? AND rowid BETWEEN ? AND ?",
            canonical, text, first, last).rows_affected
        end
        return changed if size < chunk_size
      end
    end

    # ---- Type coercion at row-read time -----------------------------------
    #
    # SQLite returns these custom types as `String`/`Bytes`/`Nil`; Postgres
    # returns them through native decoders (`UUID`, `JSON::Any`,
    # `PG::Numeric`). Each helper does a runtime class dispatch so the
    # macro-emitted materializer is backend-agnostic.

    def read_uuid(rs : ::DB::ResultSet) : ::UUID?
      raw = rs.read
      case raw
      when ::UUID then raw
      when ::Nil  then nil
      when ::String
        raw.empty? ? nil : ::UUID.new(raw)
      else
        raise ::Prostore::Error.new("Unexpected wire type for UUID column: #{raw.class}")
      end
    end

    def read_decimal(rs : ::DB::ResultSet) : ::BigDecimal?
      raw = rs.read
      case raw
      when ::Nil         then nil
      when ::String      then raw.empty? ? nil : ::BigDecimal.new(raw)
      when ::PG::Numeric then ::BigDecimal.new(raw.to_s)
      else
        raise ::Prostore::Error.new("Unexpected wire type for decimal column: #{raw.class}")
      end
    end

    def read_json(rs : ::DB::ResultSet) : ::JSON::Any?
      read_json_text(rs).first
    end

    # The value and, if the database returned one, its text.
    def read_json_text(rs : ::DB::ResultSet) : {::JSON::Any?, ::String?}
      raw = rs.read
      case raw
      when ::JSON::Any        then {raw, nil}
      when ::JSON::PullParser then {::JSON::Any.new(raw), nil}
      when ::Nil              then {nil, nil}
      when ::String           then raw.empty? ? {nil, nil} : {::JSON.parse(raw), raw}
      else
        raise ::Prostore::Error.new("Unexpected wire type for JSON column: #{raw.class}")
      end
    end

    # Returns the JSON-encoded array body as a String, regardless of which
    # backend produced it (SQLite stores JSON in TEXT; Postgres returns
    # JSONB as a `JSON::PullParser`). The macro-emitted caller does the
    # per-row `Array(T).from_json(string)` step on the result.
    def read_array_json(rs : ::DB::ResultSet) : ::String?
      raw = rs.read
      case raw
      when ::Nil              then nil
      when ::String           then raw
      when ::JSON::Any        then raw.to_json
      when ::JSON::PullParser then raw.read_raw # keeps all digits of decimals
      else
        raise ::Prostore::Error.new("Unexpected wire type for array column: #{raw.class}")
      end
    end

    # Read an `Int64?` from a result set, accepting any integer-typed wire
    # form. SQLite returns INTEGER columns as Int64 already; Postgres may
    # return Int32 for narrower column types. Used by the enum_int reader to
    # stay agnostic to the live column width.
    def read_int64(rs : ::DB::ResultSet) : ::Int64?
      raw = rs.read
      case raw
      when ::Nil   then nil
      when ::Int64 then raw
      when ::Int32 then raw.to_i64
      when ::Int16 then raw.to_i64
      when ::Int8  then raw.to_i64
      else
        raise ::Prostore::Error.new("Unexpected wire type for enum_int column: #{raw.class}")
      end
    end

    # Read a `Time` or `Time?`. SQLite stores times as text, and the driver's
    # `Time.parse` takes most of the time needed to load a simple record.
    def read_time(rs : ::DB::ResultSet, type : T.class) : T forall T
      return rs.read(T) unless rs.is_a?(::SQLite3::ResultSet)
      {% if T.nilable? %}
        rs.read(::String?).try { |text| parse_sqlite_time(text) }
      {% else %}
        parse_sqlite_time(rs.read(::String))
      {% end %}
    end

    # Parses the formats that the driver and `CURRENT_TIMESTAMP` write. All other
    # texts are left to the driver's formats, including the errors they raise.
    def parse_sqlite_time(text : String) : ::Time
      parse_plain_time(text.to_slice) || begin
        format = text.includes?('.') ? ::SQLite3::DATE_FORMAT_SUBSECOND : ::SQLite3::DATE_FORMAT_SECOND
        ::Time.parse(text, format, ::Time::Location::UTC)
      end
    end

    TIME_SEPARATORS = { {4, '-'}, {7, '-'}, {10, ' '}, {13, ':'}, {16, ':'} }

    # `YYYY-MM-DD HH:MM:SS`, optionally with `.mmm`; nil for anything else.
    private def parse_plain_time(text : Bytes) : ::Time?
      return unless text.size == 19 || (text.size == 23 && text[19] == '.'.ord)
      return unless TIME_SEPARATORS.all? { |(index, char)| text[index] == char.ord }
      year = digits(text, 0, 4) || return
      month = digits(text, 5, 2) || return
      day = digits(text, 8, 2) || return
      hour = digits(text, 11, 2) || return
      minute = digits(text, 14, 2) || return
      second = digits(text, 17, 2) || return
      millisecond = text.size == 23 ? (digits(text, 20, 3) || return) : 0
      return unless year > 0 && 1 <= month <= 12 && 1 <= day <= ::Time.days_in_month(year, month)
      return unless hour < 24 && minute < 60 && second < 60
      ::Time.utc(year, month, day, hour, minute, second, nanosecond: millisecond * 1_000_000)
    end

    private def digits(text : Bytes, start : Int32, count : Int32) : Int32?
      value = 0
      count.times do |offset|
        digit = text[start + offset].to_i32 - '0'.ord
        return unless 0 <= digit <= 9
        value = value * 10 + digit
      end
      value
    end

    # Read one value of `field` as the type the caller asked for.
    def read_value(rs : ::DB::ResultSet, type : T.class, field : Schema::Field) : T forall T
      {% begin %}
      {% types = T.union_types.reject { |candidate| candidate == Nil } %}
      {% raise "`as:` needs a single type, optionally nilable, not #{T}" unless types.size == 1 %}
      {% base = types.first %}
      value = {% if base == ::UUID %}
                read_uuid(rs)
              {% elsif base == ::BigDecimal %}
                read_decimal(rs)
              {% elsif base == ::JSON::Any %}
                read_json(rs)
              {% elsif base == ::Time %}
                read_time(rs, ::Time?)
              {% elsif base < ::Enum %}
                read_enum(rs, {{ base }}, field)
              {% elsif base < ::Array %}
                read_array_json(rs).try { |json| {{ base }}.from_json(json) }
              {% elsif base < ::Int || base < ::Float %}
                read_number(rs, {{ base }}, field)
              {% else %}
                rs.read({{ base }}?)
              {% end %}
      {% if T.nilable? %}
        value
      {% else %}
        value.nil? ? raise(::Prostore::Error.new("#{field.name} is NULL in some rows; use `as: #{T}?`")) : value
      {% end %}
      {% end %}
    end

    private def read_number(rs : ::DB::ResultSet, type : N.class, field : Schema::Field) : N? forall N
      raw = rs.read
      return if raw.nil?
      return N.new(raw) if raw.is_a?(::Int)
      {% if N < ::Float %}
        return N.new(raw) if raw.is_a?(::Float)
      {% end %}
      raise ::Prostore::Error.new("#{field.name} contains a #{raw.class} and cannot be read as #{N}")
    end

    private def read_enum(rs : ::DB::ResultSet, type : E.class, field : Schema::Field) : E? forall E
      case field.portable_type
      when "enum_int"
        read_int64(rs).try { |value| E.from_value(value) }
      when "enum_string"
        rs.read(::String?).try do |wire|
          member = field.enum_members.try(&.find { |candidate| candidate.wire_name == wire })
          E.parse(member ? member.name : wire)
        end
      else
        raise ::Prostore::Error.new("#{field.name} is not an enum and cannot be read as #{E}")
      end
    end

    # ---- Instance CRUD helpers --------------------------------------------

    # INSERT a row from explicit column/value lists. If `auto_increment_column`
    # is supplied, the column is omitted from the INSERT and the new ID is
    # returned via `adapter.insert_returning_id`. Otherwise the call returns
    # `nil` and the caller is responsible for whatever PK ergonomics fit.
    def insert(adapter : Adapter::Base,
               db : Adapter::Base::Executor,
               table : String,
               columns : Array(String),
               values : Array(::DB::Any),
               auto_increment_column : String? = nil) : Int64?
      cols = columns.map { |col| adapter.quote_ident(col) }.join(", ")
      placeholders = (1..columns.size).map { |i| adapter.placeholder(i) }.join(", ")
      sql = "INSERT INTO #{adapter.quote_ident(table)} " +
            (columns.empty? ? "DEFAULT VALUES" : "(#{cols}) VALUES (#{placeholders})")

      if auto_increment_column
        adapter.insert_returning_id(db, sql, args: values, id_column: auto_increment_column)
      else
        db.exec(sql, args: values)
        nil
      end
    end

    # INSERT many rows, all or none. Returns their ids if there is an
    # `auto_increment_column`, else an empty array.
    def insert_all(conn : Connection,
                   table : String,
                   columns : Array(String),
                   rows : Array(Array(::DB::Any)),
                   auto_increment_column : String?) : Array(Int64)
      ids = [] of Int64
      adapter = conn.adapter
      conn.transaction do
        if columns.empty?
          # There is no multi-row form of DEFAULT VALUES.
          rows.each do |row|
            id = insert(adapter, conn.executor, table, columns, row, auto_increment_column)
            ids << id if id
          end
        else
          each_batch(rows, columns.size) do |batch|
            sql = insert_sql(adapter, table, columns, batch.size)
            if auto_increment_column
              ids.concat(adapter.insert_returning_ids(conn.executor, sql, batch.flatten, auto_increment_column, batch.size))
            else
              conn.executor.exec(sql, args: batch.flatten)
            end
          end
        end
      end
      ids
    end

    # INSERT many rows, all or none. If a row with the same `on` columns exists,
    # set its `update` columns instead. Returns the number of written rows.
    def upsert_all(conn : Connection,
                   schema : Schema::Definition,
                   columns : Array(String),
                   rows : Array(Array(::DB::Any)),
                   on : Array(String),
                   update : Array(String)?) : Int64
      check_upsert(schema, columns, rows, on, update)
      adapter = conn.adapter
      # An existing row keeps its primary key.
      changes = (update || columns - on - [schema.primary_key.try(&.name)].compact).map do |name|
        quoted = adapter.quote_ident(name)
        "#{quoted} = excluded.#{quoted}"
      end
      action = changes.empty? ? "NOTHING" : "UPDATE SET #{changes.join(", ")}"
      conflict = " ON CONFLICT (#{on.map { |name| adapter.quote_ident(name) }.join(", ")}) DO #{action}"

      written = 0_i64
      conn.transaction do
        each_batch(rows, columns.size) do |batch|
          sql = insert_sql(adapter, schema.table_name, columns, batch.size) + conflict
          written += conn.executor.exec(sql, args: batch.flatten).rows_affected
        end
      end
      written
    end

    # `on:` and `update:` take one field or a list.
    def field_names(fields : Enumerable) : Array(String)
      fields.map(&.to_s).to_a
    end

    def field_names(field : Symbol | String) : Array(String)
      [field.to_s]
    end

    private def check_upsert(schema, columns, rows, on, update) : Nil
      table = schema.table_name
      if unknown = (on + (update || [] of String)).find { |name| !columns.includes?(name) }
        raise ::Prostore::Error.new("Cannot upsert into #{table}: #{unknown} is not a field that is inserted")
      end

      unique = schema.indexes.any? do |index|
        index.unique && index.btree? && index.where_sql.nil? && index.columns.to_set == on.to_set
      end
      unless unique || schema.primary_key.try(&.name).try { |name| on == [name] }
        raise ::Prostore::Error.new(
          "Cannot upsert into #{table}: `on` must be the primary key or the columns of a unique index " \
          "without `where`, got #{on.join(", ")}")
      end

      # PostgreSQL rejects this, SQLite would let the last one win.
      positions = on.map { |name| columns.index!(name) }
      seen = Set(Array(::DB::Any)).new
      rows.each do |row|
        key = positions.map { |position| row[position] }
        next if key.any?(Nil) || seen.add?(key)
        raise ::Prostore::Error.new("Cannot upsert into #{table}: two records have the same #{on.join(", ")}")
      end
    end

    private def insert_sql(adapter : Adapter::Base, table : String, columns : Array(String), row_count : Int32) : String
      index = 0
      tuples = Array.new(row_count) do
        placeholders = columns.map do
          index += 1
          adapter.placeholder(index)
        end
        "(#{placeholders.join(", ")})"
      end
      "INSERT INTO #{adapter.quote_ident(table)} (#{columns.join(", ") { |name| adapter.quote_ident(name) }}) " \
      "VALUES #{tuples.join(", ")}"
    end

    # Both databases limit the parameters of a statement; SQLite allows 32766.
    MAX_PARAMETERS = 32_000
    MAX_BATCH_ROWS =    256

    # The drivers keep every statement they have prepared. Batch sizes are powers
    # of two, so that there are only a few different ones.
    private def each_batch(rows : Array(Array(::DB::Any)), column_count : Int32, &) : Nil
      limit = Math.min(MAX_BATCH_ROWS, MAX_PARAMETERS // column_count)
      size = 1
      while size * 2 <= limit
        size *= 2
      end
      start = 0
      while start < rows.size
        while size > rows.size - start
          size //= 2
        end
        yield rows[start, size]
        start += size
      end
    end

    # Returns the number of rows with this primary key: 0 or 1.
    def update(adapter : Adapter::Base,
               db : Adapter::Base::Executor,
               table : String,
               columns : Array(String),
               values : Array(::DB::Any),
               pk_column : String,
               pk_value : ::DB::Any) : Int64
      sets = columns.map_with_index { |col, idx| "#{adapter.quote_ident(col)} = #{adapter.placeholder(idx + 1)}" }.join(", ")
      sql = "UPDATE #{adapter.quote_ident(table)} SET #{sets} " \
            "WHERE #{adapter.quote_ident(pk_column)} = #{adapter.placeholder(values.size + 1)}"
      args = values.dup
      args << pk_value
      db.exec(sql, args: args).rows_affected
    end

    def delete(adapter : Adapter::Base,
               db : Adapter::Base::Executor,
               table : String,
               pk_column : String,
               pk_value : ::DB::Any) : Nil
      db.exec(
        "DELETE FROM #{adapter.quote_ident(table)} " \
        "WHERE #{adapter.quote_ident(pk_column)} = #{adapter.placeholder(1)}",
        pk_value
      )
    end

    DEFAULT_CHUNK_SIZE = 1_000

    # Walk the table in chunks, invoking `lambda` on each row. The
    # `WHERE col IS NULL` filter is the correctness invariant from
    # ADR-0009 invariant 3 — re-running the loop is a no-op for already-
    # populated rows, which makes the operation idempotent under retry.
    #
    # `columns` maps live column names to field names: fields renamed in this
    # migration still have their old column name here, because renames run
    # after adds. `load` reads a row and returns a proc that calls the user's
    # lambda and returns {primary key, new value}. The lambda runs only after
    # the whole chunk was read, so it can query the database itself.
    def run_lambda_backfill(adapter : Adapter::Base,
                            executor : Adapter::Base::Executor,
                            table : String,
                            column : String,
                            columns : Hash(String, String),
                            pk_column : String,
                            load : DB::ResultSet, Array(String) -> (-> {DB::Any, DB::Any}),
                            chunk_size : Int32 = DEFAULT_CHUNK_SIZE) : Nil
      column_quoted = adapter.quote_ident(column)
      table_quoted = adapter.quote_ident(table)
      pk_quoted = adapter.quote_ident(columns.key_for?(pk_column) || pk_column)
      select_list = columns.keys.map { |name| adapter.quote_ident(name) }.join(", ")
      field_names = columns.values

      loop do
        batch = [] of -> {DB::Any, DB::Any}
        executor.query_each(
          "SELECT #{select_list} FROM #{table_quoted} WHERE #{column_quoted} IS NULL " \
          "LIMIT #{adapter.placeholder(1)}",
          chunk_size
        ) do |rs|
          batch << load.call(rs, field_names)
        end

        break if batch.empty?

        batch.each do |compute|
          pk_value, new_value = compute.call
          if new_value.nil?
            # The row would stay NULL and be selected again forever.
            raise Prostore::MigrationError.new(
              "Crystal-lambda backfill of #{table}.#{column} returned nil for the row with " \
              "#{pk_column} = #{pk_value}. It must return a value for every row."
            )
          end
          executor.exec(
            "UPDATE #{table_quoted} SET #{column_quoted} = #{adapter.placeholder(1)} " \
            "WHERE #{pk_quoted} = #{adapter.placeholder(2)}",
            new_value, pk_value
          )
        end
      end
    end

    # The stored form of a backfill lambda's result.
    def coerce_backfill(value : ::Enum, portable_type : String, naming : Symbol) : ::DB::Any
      coerce_for_write(value, portable_type, naming)
    end

    def coerce_backfill(value, portable_type : String, naming : Symbol) : ::DB::Any
      coerce_for_write(value, portable_type)
    end
  end
end
