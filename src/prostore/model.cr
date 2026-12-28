require "json"
require "./connection"
require "./schema"
require "./schema/fingerprint"
require "./types"

module Prostore
  # Global registry of declared model classes. Populated by the
  # `Prostore::Model.inherited` hook.
  @@models = [] of Prostore::Model.class

  def self.models : Array(Prostore::Model.class)
    @@models
  end

  # Reset the registry. Used in tests; not part of the public API.
  def self.__reset_for_test
    @@models.clear
  end

  # Default connection used by query/CRUD methods when no explicit
  # connection is supplied. Set once at app boot via `Prostore.connect(url)`.
  @@default_connection : Connection? = nil

  def self.connect(url : String, adapter : Symbol? = nil) : Connection
    @@default_connection = Connection.open(url, adapter)
  end

  def self.default_connection=(conn : Connection?)
    @@default_connection = conn
  end

  def self.default_connection : Connection
    @@default_connection || raise Prostore::Error.new(
      "No default connection. Call `Prostore.connect(url)` at app boot " \
      "or assign `Prostore.default_connection = conn` for tests."
    )
  end

  def self.default_connection? : Connection?
    @@default_connection
  end

  # Base class for all prostore-managed models.
  #
  # Subclasses declare their schema in the class body via the macros installed
  # by `inherited` and the macros defined in `macros.cr`. At compile time, a
  # `Prostore::Schema::Definition` value is built and exposed as
  # `Class.prostore_schema`.
  abstract class Model
    @__prostore_persisted : Bool = false

    # Fields loaded by a `select` projection or assigned since; nil when the
    # record is complete. `save` writes only these, so it cannot overwrite
    # columns the query did not read.
    @__prostore_loaded : Set(String)? = nil

    def persisted? : Bool
      @__prostore_persisted
    end

    def __prostore_mark_persisted! : Nil
      @__prostore_persisted = true
    end

    def __prostore_mark_partial!(columns : Array(String)) : Nil
      @__prostore_loaded = columns.to_set
    end

    # Whether `save` may write this field.
    protected def __prostore_writable?(name : String) : Bool
      loaded = @__prostore_loaded
      loaded.nil? || loaded.includes?(name)
    end

    # A field has been assigned, so `save` may write it even if it was not
    # selected.
    protected def __prostore_assigned(name : String) : Nil
      @__prostore_loaded.try(&.add(name))
    end

    # What `inherited` defines for each model. Without these, a program that has
    # no model does not compile, because the runner calls them on any model.

    # :nodoc:
    def self.prostore_table_name : String
      __prostore_abstract(String)
    end

    # :nodoc:
    def self.prostore_schema : Schema::Definition
      __prostore_abstract(Schema::Definition)
    end

    # :nodoc:
    def self.prostore_fingerprint : String
      __prostore_abstract(String)
    end

    # :nodoc:
    def self.__prostore_run_backfill(adapter : Adapter::Base,
                                     executor : Adapter::Base::Executor,
                                     tag : Int32,
                                     columns : Hash(String, String)) : Nil
      __prostore_abstract(Nil)
    end

    # Always raises. The compiler must not notice, or it cannot tell the types of
    # the code that uses the result.
    private def self.__prostore_abstract(type : T.class) : T forall T
      Array(T).new.first do
        raise Prostore::Error.new("#{self} is not a table: inherit from it and declare the fields there")
      end
    end

    # Per-subclass accumulators set up here, and the `macro finished` that
    # synthesizes the schema struct. Nested inside `inherited` so it fires
    # per-subclass (the pattern verified in the macro spike).
    #
    # Default table name derivation: snake_case the class name with no
    # pluralization (ADR-0014). `OrderItem` → `order_item`.
    macro inherited
      # Macro-time accumulators populated by the DSL macros.
      FIELDS                     = [] of Nil
      INDEXES                    = [] of Nil
      FOREIGN_KEYS               = [] of Nil
      QUERIES                    = [] of Nil
      RESERVED_FIELD_TAGS        = [] of Nil
      RESERVED_INDEX_TAGS        = [] of Nil
      RESERVED_FOREIGN_KEY_TAGS  = [] of Nil

      # Default table name (overridden by `table_name`).
      {% snake_name = @type.name.stringify.gsub(/([A-Z])([A-Z][a-z])/, "\\1_\\2").gsub(/([a-z\d])([A-Z])/, "\\1_\\2").gsub(/::/, "_").downcase %}
      TABLE_NAME = {{ snake_name }}

      # Register at runtime.
      ::Prostore.models << self

      macro finished
        # Resolve the table name override (if any) — the `table_name` macro
        # appends to a sentinel constant which we read here.
        {% verbatim do %}
          {%
            override = @type.constant("TABLE_NAME_OVERRIDE")
            table_name = override || @type.constant("TABLE_NAME")

            unless table_name.is_a?(StringLiteral) || table_name.is_a?(MacroId)
              raise "internal: TABLE_NAME for #{@type.name} is not a string"
            end

            if table_name.id.starts_with?("prostore_")
              raise "Table name '#{table_name.id}' starts with reserved 'prostore_' prefix (ADR-0009)"
            end
          %}

          # Validate: column names within the table must be unique.
          {%
            seen_names = {} of Nil => Nil
            @type.constant("FIELDS").each do |field|
              if seen_names.keys.includes?(field[:name])
                raise "Duplicate field name #{field[:name].id.symbolize} on #{@type.name} (tag #{field[:tag]})"
              end
              seen_names[field[:name]] = field[:tag]
            end
          %}

          # Validate: each field name does not start with `prostore_`.
          {%
            @type.constant("FIELDS").each do |field|
              if field[:name].id.stringify.starts_with?("prostore_")
                raise "Field name '#{field[:name].id}' on #{@type.name} starts with reserved 'prostore_' prefix"
              end
            end
          %}

          # Validate: a reserved field tag is not still referenced by a
          # non-reserved index or FK (ADR-0008 interlock).
          {%
            reserved_field_tags = @type.constant("RESERVED_FIELD_TAGS")
            field_names_by_tag = {} of Int32 => Symbol
            @type.constant("FIELDS").each { |field| field_names_by_tag[field[:tag]] = field[:name] }

            @type.constant("INDEXES").each do |i|
              i[:columns].each do |col|
                # Index columns are referenced by name; if the name belongs to
                # a reserved tag, that's an interlock violation. We need to
                # check whether the column name exists among active fields.
                col_name = col
                unless @type.constant("FIELDS").any? { |field| field[:name] == col_name }
                  raise "Index #{i[:tag]} on #{@type.name} references unknown or reserved field #{col_name.id.symbolize} (ADR-0008 interlock)"
                end
              end
            end

            @type.constant("FOREIGN_KEYS").each do |fk|
              fk[:columns].each do |col|
                col_name = col
                unless @type.constant("FIELDS").any? { |field| field[:name] == col_name }
                  raise "Foreign key #{fk[:tag]} on #{@type.name} references unknown or reserved source field #{col_name.id.symbolize} (ADR-0008 interlock)"
                end
              end
            end
          %}

          # Validate: search and JSON indexes need matching field types (ADR-0018,
          # ADR-0019).
          {%
            @type.constant("INDEXES").each do |i|
              i[:columns].each do |col|
                field = @type.constant("FIELDS").find { |candidate| candidate[:name] == col }
                if i[:kind] == "search" && field[:portable_type] != "string"
                  raise "search_index #{i[:tag]} on #{@type.name}: field #{col.id.symbolize} must be a String (ADR-0018)"
                end
                if i[:kind] == "search" && ["rank", "rowid"].includes?(col.id.stringify)
                  raise "search_index #{i[:tag]} on #{@type.name}: SQLite FTS5 reserves the column name #{col.id} (ADR-0018)"
                end
                if i[:kind] == "json" && field[:portable_type] != "json"
                  raise "json_index #{i[:tag]} on #{@type.name}: field #{col.id.symbolize} must be a JSON::Any (ADR-0019)"
                end
              end
              if i[:kind] == "search"
                pk = @type.constant("FIELDS").find { |field| field[:primary] }
                unless pk && (pk[:portable_type] == "int32" || pk[:portable_type] == "int64")
                  raise "search_index #{i[:tag]} on #{@type.name} requires an Int32 or Int64 primary key (ADR-0018)"
                end
              end
            end
          %}

          # Validate: `:set_default` on_delete/on_update requires `default:` on
          # the source field (ADR-0012).
          {%
            @type.constant("FOREIGN_KEYS").each do |fk|
              if fk[:on_delete] == :set_default || fk[:on_update] == :set_default
                fk[:columns].each do |col|
                  source = @type.constant("FIELDS").find { |field| field[:name] == col }
                  if source && !source[:has_default]
                    raise "Foreign key #{fk[:tag]} on #{@type.name} uses :set_default but source field #{col.id.symbolize} has no default: option (ADR-0012)"
                  end
                end
              end
            end
          %}

          # Synthesize Class.prostore_table_name, .prostore_schema,
          # .prostore_fingerprint.

          def self.prostore_table_name : String
            {{ table_name.id.stringify }}
          end

          @@__cached_schema : ::Prostore::Schema::Definition?
          @@__cached_field_names : ::Array(::String)?

          # Built once: every query needs it.
          def self.prostore_schema : ::Prostore::Schema::Definition
            @@__cached_schema ||= __prostore_build_schema
          end

          def self.__prostore_field_names : ::Array(::String)
            @@__cached_field_names ||= prostore_schema.fields.map(&.name)
          end

          def self.__prostore_build_schema : ::Prostore::Schema::Definition
            ::Prostore::Schema::Definition.new(
              table_name: prostore_table_name,
              fields: [
                {% for f in @type.constant("FIELDS") %}
                  ::Prostore::Schema::Field.new(
                    tag: {{ f[:tag] }},
                    name: {{ f[:name].id.stringify }},
                    crystal_type: {{ f[:crystal_type] }},
                    portable_type: {{ f[:portable_type].id.stringify }},
                    nullable: {{ f[:nullable] }},
                    primary: {{ f[:primary] }},
                    auto_increment: {{ f[:auto_increment] }},
                    has_default: {{ f[:has_default] }},
                    {% if f[:default_member] %}
                    default_sql: ::Prostore::Records.enum_default_sql({{ f[:default_member] }}, {{ f[:portable_type] }}, {{ f[:enum_naming] }}),
                    {% elsif f[:portable_type] == "decimal" %}
                    default_sql: ::Prostore::Records.decimal_default_sql({{ f[:default_sql] }}),
                    {% else %}
                    default_sql: {{ f[:default_sql] }},
                    {% end %}
                    has_backfill: {{ f[:has_backfill] }},
                    {% if f[:backfill_member] %}
                    backfill_sql: ::Prostore::Records.enum_default_sql({{ f[:backfill_member] }}, {{ f[:portable_type] }}, {{ f[:enum_naming] }}),
                    {% elsif f[:portable_type] == "decimal" %}
                    backfill_sql: ::Prostore::Records.decimal_default_sql({{ f[:backfill_sql] }}),
                    {% else %}
                    backfill_sql: {{ f[:backfill_sql] }},
                    {% end %}
                    has_lazy: {{ f[:has_lazy] }},
                    {% if f[:is_enum] %}
                    enum_members: {{ f[:enum_class_id].id }}.values.map { |__m|
                      ::Prostore::Schema::EnumMember.new(
                        name: __m.to_s,
                        value: __m.value.to_i64,
                        wire_name: ::Prostore::Schema::NameConversion.apply(__m.to_s, {{ f[:enum_naming] }}),
                      )
                    },
                    enum_is_flags: {{ f[:enum_is_flags] }},
                    {% end %}
                  ),
                {% end %}
              ] of ::Prostore::Schema::Field,
              indexes: [
                {% for i in @type.constant("INDEXES") %}
                  ::Prostore::Schema::Index.new(
                    tag: {{ i[:tag] }},
                    name: ::Prostore::Schema::Identifier.shorten({{ i[:name] }}),
                    columns: [{% for c in i[:columns] %}{{ c.id.stringify }},{% end %}] of ::String,
                    unique: {{ i[:unique] }},
                    where_sql: {{ i[:where_sql] }},
                    kind: {{ i[:kind] }},
                    language: {{ i[:language] }},
                    path: {% if i[:path] %}[{% for key in i[:path] %}{{ key }},{% end %}] of ::String{% else %}nil{% end %},
                  ),
                {% end %}
              ] of ::Prostore::Schema::Index,
              foreign_keys: [
                {% for fk in @type.constant("FOREIGN_KEYS") %}
                  ::Prostore::Schema::ForeignKey.new(
                    tag: {{ fk[:tag] }},
                    name: ::Prostore::Schema::Identifier.shorten({{ fk[:name] }}),
                    columns: [{% for c in fk[:columns] %}{{ c.id.stringify }},{% end %}] of ::String,
                    references_table: {{ fk[:references] }}.prostore_table_name,
                    references_columns: [{% for c in fk[:references_columns] %}{{ c.id.stringify }},{% end %}] of ::String,
                    on_delete: {{ fk[:on_delete] }},
                    on_update: {{ fk[:on_update] }},
                  ),
                {% end %}
              ] of ::Prostore::Schema::ForeignKey,
              queries: [
                {% for q in @type.constant("QUERIES") %}
                  ::Prostore::Schema::Query.new(
                    name: {{ q[:name] }},
                    calls: [
                      {% for c in q[:calls] %}
                        ::Prostore::Schema::Call.new(
                          name: {{ c[:name] }},
                          arity: {{ c[:arity] }},
                          named_arg_keys: [{% for k in c[:named_arg_keys] %}{{ k }},{% end %}] of ::String,
                          positional_symbols: [{% for s in c[:positional_symbols] %}{{ s }},{% end %}] of ::String,
                        ),
                      {% end %}
                    ] of ::Prostore::Schema::Call,
                  ),
                {% end %}
              ] of ::Prostore::Schema::Query,
              reserved_field_tags: [{% for t in @type.constant("RESERVED_FIELD_TAGS") %}{{ t }},{% end %}] of ::Int32,
              reserved_index_tags: [{% for t in @type.constant("RESERVED_INDEX_TAGS") %}{{ t }},{% end %}] of ::Int32,
              reserved_foreign_key_tags: [{% for t in @type.constant("RESERVED_FOREIGN_KEY_TAGS") %}{{ t }},{% end %}] of ::Int32,
            )
          end

          @@__cached_fingerprint : String?

          def self.prostore_fingerprint : String
            @@__cached_fingerprint ||= ::Prostore::Schema::Fingerprint.compute(prostore_schema)
          end

          # ---- Per-field accessors and row materialization ----------------
          {% for f in @type.constant("FIELDS") %}
            @{{ f[:name].id }} : {{ f[:ruby_type] }}?

            def {{ f[:name].id }} : {{ f[:ruby_type] }}{{ f[:nullable] ? "".id : "?".id }}
              {% if f[:has_lazy] %}
                # Lazy field: materialize via lambda if not yet set.
                raw = @{{ f[:name].id }}
                if raw.nil?
                  {% if f[:lazy_lambda].is_a?(ProcLiteral) && f[:lazy_lambda].args.size == 0 %}
                    computed = ({{ f[:lazy_lambda] }}).call
                  {% else %}
                    computed = ({{ f[:lazy_lambda] }}).call(self)
                  {% end %}
                  @{{ f[:name].id }} = computed
                  computed
                else
                  raw
                end
              {% else %}
                {% if f[:nullable] %}
                  @{{ f[:name].id }}
                {% else %}
                  raw = @{{ f[:name].id }}
                  if raw.nil?
                    raise Prostore::Error.new({{ "Field #{f[:name].id} on #{@type.name} is not set" }})
                  end
                  raw
                {% end %}
              {% end %}
            end

            def {{ f[:name].id }}=(value : {{ f[:ruby_type] }}{{ f[:nullable] ? "".id : "?".id }})
              @{{ f[:name].id }} = value
              __prostore_assigned({{ f[:name].id.stringify }})
              value
            end
          {% end %}

          # The primary key in the form it is stored.
          def __prostore_key : ::DB::Any
            {% key_field = @type.constant("FIELDS").find { |field| field[:primary] } %}
            {% if key_field && key_field[:is_enum] %}
              ::Prostore::Records.coerce_for_write(@{{ key_field[:name].id }}, {{ key_field[:portable_type] }}, {{ key_field[:enum_naming] }})
            {% elsif key_field %}
              ::Prostore::Records.coerce_for_write(@{{ key_field[:name].id }}, {{ key_field[:portable_type] }})
            {% end %}
          end

          # The fields as they are stored in the database (ADR-0022). Values that
          # cannot change in place are kept as they are. JSON and arrays are kept
          # as text and bytes as a hash, to notice changes inside of them. The
          # primary key is left out, because `save` does not write it.
          #
          # Every record has one, so it is kept small: a nilable number would take
          # twice the space. One byte per field tells whether there is a value, and
          # the fields are sorted by size to avoid gaps.
          struct ProstoreStored
            # `save` writes a field whose stored value is not known.
            UNKNOWN = 0_u8
            NULL    = 1_u8
            VALUE   = 2_u8

            {%
              small = {"int32" => 1, "uint32" => 1, "float32" => 1, "enum_int" => 1, "enum_string" => 1,
                       "int16" => 2, "uint16" => 2, "int8" => 3, "uint8" => 3, "bool" => 3}
            %}
            {% for size in [0, 1, 2, 3] %}
              {% for f in @type.constant("FIELDS") %}
                {% if !f[:primary] && (small[f[:portable_type]] || 0) == size %}
                  {% text = f[:portable_type] == "json" || f[:portable_type].starts_with?("array_") %}
                  {% type = text ? "::String".id : (f[:portable_type] == "bytes" ? "::UInt64".id : f[:ruby_type]) %}
                  {% if type.stringify == "::String" || type.stringify == "String" %}
                    @{{ f[:name].id }} : ::String? = nil
                  {% else %}
                    @{{ f[:name].id }} = uninitialized {{ type }}
                  {% end %}

                  def {{ f[:name].id }} : {{ type }}?
                    @{{ f[:name].id }} if @state_{{ f[:name].id }} == VALUE
                  end

                  # Nil means NULL.
                  def {{ f[:name].id }}=(value : {{ type }}?)
                    if value.nil?
                      @state_{{ f[:name].id }} = NULL
                    else
                      @{{ f[:name].id }} = value
                      @state_{{ f[:name].id }} = VALUE
                    end
                  end

                  def known_{{ f[:name].id }}? : ::Bool
                    @state_{{ f[:name].id }} != UNKNOWN
                  end

                  def forget_{{ f[:name].id }} : ::Nil
                    @state_{{ f[:name].id }} = UNKNOWN
                  end
                {% end %}
              {% end %}
            {% end %}

            {% for f in @type.constant("FIELDS") %}
              {% unless f[:primary] %}
                @state_{{ f[:name].id }} : ::UInt8 = UNKNOWN
              {% end %}
            {% end %}
          end

          @[::JSON::Field(ignore: true)]
          @__prostore_stored : ProstoreStored = ProstoreStored.new

          {% for f in @type.constant("FIELDS") %}
            # Called when the field was read. `text` is what the database
            # returned for a JSON or array field, if it is available.
            protected def __prostore_remember_{{ f[:name].id }}(text : ::String? = nil) : ::Nil
              {% if f[:primary] %}
                # Not kept.
              {% elsif f[:portable_type] == "json" || f[:portable_type].starts_with?("array_") %}
                @__prostore_stored.{{ f[:name].id }} = text || @{{ f[:name].id }}.try(&.to_json)
              {% elsif f[:portable_type] == "bytes" %}
                @__prostore_stored.{{ f[:name].id }} = @{{ f[:name].id }}.try(&.hash)
              {% else %}
                @__prostore_stored.{{ f[:name].id }} = @{{ f[:name].id }}
              {% end %}
            end
          {% end %}

          # The current values, in the form they are remembered.
          protected def __prostore_snapshot : ProstoreStored
            current = ProstoreStored.new
            {% for f in @type.constant("FIELDS") %}
              {% if f[:primary] %}
                # Not kept.
              {% elsif f[:portable_type] == "json" || f[:portable_type].starts_with?("array_") %}
                current.{{ f[:name].id }} = @{{ f[:name].id }}.try(&.to_json)
              {% elsif f[:portable_type] == "bytes" %}
                current.{{ f[:name].id }} = @{{ f[:name].id }}.try(&.hash)
              {% else %}
                current.{{ f[:name].id }} = @{{ f[:name].id }}
              {% end %}
            {% end %}
            current
          end

          # The fields at `positions` were written with the values in `current`.
          # In a transaction this counts only after the commit: a rollback would
          # undo it, and `save` has to write them again.
          protected def __prostore_mark_stored(conn : ::Prostore::Connection, current : ProstoreStored,
                                               positions : ::Enumerable(::Int32)) : ::Nil
            if conn.in_transaction?
              __prostore_copy_stored(ProstoreStored.new, positions)
            end
            conn.on_commit { __prostore_copy_stored(current, positions) }
          end

          private def __prostore_copy_stored(source : ProstoreStored, positions : ::Enumerable(::Int32)) : ::Nil
            positions.each do |position|
              {% for f, position in @type.constant("FIELDS") %}
                {% unless f[:primary] %}
                  if position == {{ position }}
                    if source.known_{{ f[:name].id }}?
                      @__prostore_stored.{{ f[:name].id }} = source.{{ f[:name].id }}
                    else
                      @__prostore_stored.forget_{{ f[:name].id }}
                    end
                  end
                {% end %}
              {% end %}
            end
          end

          # Run an eager Crystal-lambda backfill for the given column tag.
          # Iterates rows where the column IS NULL, calls the lambda, writes
          # the result back. The step executor delegates here when it sees a
          # BackfillCrystalLambda step for this model.
          #
          # `columns` maps the live column names to field names.
          def self.__prostore_run_backfill(adapter : ::Prostore::Adapter::Base,
                                          executor : ::Prostore::Adapter::Base::Executor,
                                          tag : ::Int32,
                                          columns : ::Hash(::String, ::String)) : ::Nil
            {% backfill_pk = @type.constant("FIELDS").find { |field| field[:primary] } %}
            {% unless backfill_pk %}
              raise ::Prostore::MigrationError.new(
                "Crystal-lambda backfill on #{self.name} requires a primary key field"
              )
            {% else %}
            case tag
            {% for f in @type.constant("FIELDS") %}
              {% if f[:backfill_lambda] %}
            when {{ f[:tag] }}
              ::Prostore::Records.run_lambda_backfill(
                adapter, executor, prostore_table_name,
                {{ f[:name].id.stringify }}, columns, {{ backfill_pk[:name].id.stringify }},
                ->(rs : ::DB::ResultSet, names : ::Array(::String)) {
                  row = self.__prostore_load_partial(rs, names)
                  -> {
                    {% if f[:backfill_lambda].is_a?(ProcLiteral) && f[:backfill_lambda].args.size == 0 %}
                      value = ({{ f[:backfill_lambda] }}).call
                    {% else %}
                      value = ({{ f[:backfill_lambda] }}).call(row)
                    {% end %}
                    {
                      ::Prostore::Records.coerce_for_write(row.{{ backfill_pk[:name].id }}, {{ backfill_pk[:portable_type] }}),
                      ::Prostore::Records.coerce_backfill(value, {{ f[:portable_type] }}, {{ f[:enum_naming] || :as_declared }}),
                    }
                  }
                },
              )
              {% end %}
            {% end %}
            else
              raise ::Prostore::MigrationError.new(
                "No Crystal-lambda backfill registered on #{self.name} for field tag #{tag}"
              )
            end
            {% end %}
          end

          # Materialize an instance from a `DB::ResultSet` whose columns are
          # in the order this model's `prostore_schema.fields` declares.
          # The Builder's renderer SELECTs in that exact order so reads line
          # up with assignments.
          def self.__prostore_load_from_rs(rs : ::DB::ResultSet) : self
            instance = self.allocate
            {% for f in @type.constant("FIELDS") %}
              ___assign_from_rs(instance, rs, {{ f }})
            {% end %}
            instance.__prostore_mark_persisted!
            instance
          end

          # Partial materializer for projection-aware queries (`select`):
          # reads only the named columns in the given order, leaving other
          # ivars at their default (nil). Used by `Query::Builder` when the
          # user has constrained the SELECT list.
          def self.__prostore_load_partial(rs : ::DB::ResultSet, columns : ::Array(::String)) : self
            instance = self.allocate
            columns.each do |col|
              case col
              {% for f in @type.constant("FIELDS") %}
              when {{ f[:name].id.stringify }}
                ___assign_from_rs(instance, rs, {{ f }})
              {% end %}
              else
                raise ::Prostore::Error.new("Unknown column #{col} for {{ @type.name }} partial materialization")
              end
            end
            instance.__prostore_mark_partial!(columns)
            instance.__prostore_mark_persisted!
            instance
          end

          # Internal helper macro: reads one field from a result set and
          # assigns it on the instance, with coercion per portable type.
          # Custom types route through `Records.read_*` helpers that
          # dispatch on the actual returned class so the same macro works
          # for SQLite (String/Bytes wire form) and Postgres (UUID,
          # JSON::Any, PG::Numeric native decoders).
          private macro ___assign_from_rs(instance, rs, f)
            \{% pt = f[:portable_type] %}
            \{% if pt == "uuid" %}
              \{{ instance }}.\{{ f[:name].id }} = ::Prostore::Records.read_uuid(\{{ rs }})
            \{% elsif pt == "decimal" %}
              \{{ instance }}.\{{ f[:name].id }} = ::Prostore::Records.read_decimal(\{{ rs }})
            \{% elsif pt == "time" %}
              \{{ instance }}.\{{ f[:name].id }} = ::Prostore::Records.read_time(\{{ rs }}, \{{ f[:ruby_type] }})
            \{% elsif pt == "json" %}
              ___json, ___raw = ::Prostore::Records.read_json_text(\{{ rs }})
              \{{ instance }}.\{{ f[:name].id }} = ___json
            \{% elsif pt.starts_with?("array_") %}
              ___raw = ::Prostore::Records.read_array_json(\{{ rs }})
              \{{ instance }}.\{{ f[:name].id }} = ___raw.try { |s| \{{ f[:ruby_type] }}.from_json(s) }
            \{% elsif pt == "enum_string" %}
              ___raw = \{{ rs }}.read(::String?)
              \{{ instance }}.\{{ f[:name].id }} = ___raw.try { |s|
                \{% if f[:enum_naming] == nil || f[:enum_naming] == :as_declared %}
                  \{{ f[:enum_class_id].id }}.parse(s)
                \{% else %}
                  \{{ f[:enum_class_id].id }}.values.find { |__m|
                    ::Prostore::Schema::NameConversion.apply(__m.to_s, \{{ f[:enum_naming] }}) == s
                  } || raise ::Prostore::Error.new(
                    "no \{{ f[:enum_class_id].id }} member matches wire value #{s.inspect} under naming \{{ f[:enum_naming] }} (ADR-0017)"
                  )
                \{% end %}
              }
            \{% elsif pt == "enum_int" %}
              ___raw = ::Prostore::Records.read_int64(\{{ rs }})
              \{{ instance }}.\{{ f[:name].id }} = ___raw.try { |i| \{{ f[:enum_class_id].id }}.from_value(i) }
            \{% else %}
              \{{ instance }}.\{{ f[:name].id }} = \{{ rs }}.read(\{{ f[:ruby_type] }})
            \{% end %}
            \{% if pt == "json" || pt.starts_with?("array_") %}
              \{{ instance }}.__prostore_remember_\{{ f[:name].id }}(___raw)
            \{% else %}
              \{{ instance }}.__prostore_remember_\{{ f[:name].id }}
            \{% end %}
          end

          # Public class methods for ad-hoc queries. Each returns a
          # `Prostore::Query::Builder` which can be iterated, counted, or
          # extended further.
          def self.where(**kwargs) : ::Prostore::Query::Builder(self)
            ::Prostore::Model.__prostore_builder_for(self).where(**kwargs)
          end

          def self.where(predicate : ::Prostore::Query::AST::Predicate) : ::Prostore::Query::Builder(self)
            ::Prostore::Model.__prostore_builder_for(self).where(predicate)
          end

          def self.all : ::Prostore::Query::Builder(self)
            ::Prostore::Model.__prostore_builder_for(self)
          end

          {% if @type.constant("INDEXES").any? { |i| i[:kind] == "search" } %}
            # Full-text search, best match first. See `Query::Builder#search`.
            def self.search(query : ::String, index : ::Int32? = nil) : ::Prostore::Query::Builder(self)
              ::Prostore::Model.__prostore_builder_for(self).search(query, index)
            end
          {% end %}

          def self.find?(id_value) : self?
            pk = prostore_schema.primary_key.try(&.name) ||
                 raise ::Prostore::Error.new("#{self.name}: find requires a primary key field")
            ::Prostore::Model.__prostore_builder_for(self)
              .where(::Prostore::Query::Q.eq(pk, id_value))
              .first
          end

          def self.find(id_value) : self
            find?(id_value) ||
              raise ::Prostore::Error.new("#{self.name}: no record found with primary key #{id_value.inspect}")
          end

          # ---- Instance CRUD ----------------------------------------------
          {% pk_field = @type.constant("FIELDS").find { |field| field[:primary] } %}
          {% if pk_field %}
            # The columns `save` and `insert_all` write. An auto-increment key is
            # left to the database.
            def self.__prostore_insert_columns : ::Array(::String)
              [
                {% for f in @type.constant("FIELDS") %}
                  {% unless f[:primary] && f[:auto_increment] %}
                    {{ f[:name].id.stringify }},
                  {% end %}
                {% end %}
              ] of ::String
            end

            # Apply the defaults and return the values for
            # `__prostore_insert_columns`.
            protected def __prostore_insert_values : ::Array(::DB::Any)
              # Evaluate Crystal-lambda defaults for any field that's
              # still unset at INSERT time (ADR-0004 / ADR-0011 mechanism 2,
              # new-row half). SQL.expr / symbol defaults are applied by
              # the DB via the column DEFAULT clause; lambda defaults run
              # here.
              {% for f in @type.constant("FIELDS") %}
                {% if f[:default_lambda] %}
                  if @{{ f[:name].id }}.nil?
                    {% if f[:default_lambda].is_a?(ProcLiteral) && f[:default_lambda].args.size == 0 %}
                      @{{ f[:name].id }} = ({{ f[:default_lambda] }}).call.as({{ f[:ruby_type] }})
                    {% else %}
                      @{{ f[:name].id }} = ({{ f[:default_lambda] }}).call(self).as({{ f[:ruby_type] }})
                    {% end %}
                  end
                {% end %}
              {% end %}

              # Seed scalar-literal defaults (Bool / Number / String). These
              # are also emitted into the DDL DEFAULT clause for raw-SQL
              # inserts that bypass the ORM, but the macro always lists
              # every non-PK column in the INSERT — without this step the
              # DDL DEFAULT is shadowed by the explicit NULL we'd bind from
              # the unset ivar. Mirrors the lambda block above: nil means
              # "use the declared default".
              {% for f in @type.constant("FIELDS") %}
                {% if f[:default_value] != nil %}
                  if @{{ f[:name].id }}.nil?
                    {% if f[:is_enum] && f[:default_value].is_a?(StringLiteral) %}
                      @{{ f[:name].id }} = ::Prostore::Records.enum_from_wire({{ f[:enum_class_id].id }}, {{ f[:default_value] }}, {{ f[:enum_naming] }})
                    {% elsif f[:is_enum] && f[:default_value].is_a?(NumberLiteral) %}
                      @{{ f[:name].id }} = {{ f[:enum_class_id].id }}.from_value({{ f[:default_value] }})
                    {% elsif f[:portable_type] == "decimal" && f[:default_value].is_a?(NumberLiteral) %}
                      @{{ f[:name].id }} = ::BigDecimal.new({{ f[:default_sql] }})
                    {% elsif f[:portable_type] == "decimal" %}
                      @{{ f[:name].id }} = ::BigDecimal.new({{ f[:default_value] }})
                    {% elsif f[:portable_type] == "uuid" %}
                      @{{ f[:name].id }} = ::UUID.new({{ f[:default_value] }})
                    {% elsif f[:portable_type] == "json" && f[:default_value].is_a?(StringLiteral) %}
                      @{{ f[:name].id }} = ::JSON.parse({{ f[:default_value] }})
                    {% else %}
                      @{{ f[:name].id }} = {{ f[:default_value] }}
                    {% end %}
                  end
                {% end %}
              {% end %}

              vals = [] of ::DB::Any
              {% for f in @type.constant("FIELDS") %}
                {% if f[:primary] && f[:auto_increment] %}
                  # Auto-increment PK is omitted from INSERT.
                {% else %}
                  {% if f[:is_enum] %}
                    vals << ::Prostore::Records.coerce_for_write(@{{ f[:name].id }}, {{ f[:portable_type] }}, {{ f[:enum_naming] }})
                  {% else %}
                    vals << ::Prostore::Records.coerce_for_write(@{{ f[:name].id }}, {{ f[:portable_type] }})
                  {% end %}
                {% end %}
              {% end %}
              vals
            end

            protected def __prostore_mark_inserted(new_id : ::Int64?) : Nil
              {% if pk_field[:auto_increment] %}
                if new_id
                  @{{ pk_field[:name].id }} = new_id.{{ pk_field[:portable_type] == "int32" ? "to_i32".id : "to_i64".id }}
                end
              {% end %}
              @__prostore_persisted = true
              __prostore_mark_stored(::Prostore.default_connection, __prostore_snapshot,
                0...{{ @type.constant("FIELDS").size }})
            end

            protected def __prostore_complete? : ::Bool
              @__prostore_loaded.nil?
            end

            # Insert new records with as few statements as possible, all or none
            # (ADR-0021). Like `save`, it applies defaults and sets the ids.
            def self.insert_all(records : ::Array(self)) : ::Array(self)
              if records.any?(&.persisted?)
                raise ::Prostore::Error.new("Cannot insert {{ @type.name }} records that are already saved")
              end
              ids = ::Prostore::Records.insert_all(
                ::Prostore.default_connection, prostore_table_name,
                __prostore_insert_columns, records.map(&.__prostore_insert_values),
                {{ pk_field[:auto_increment] ? pk_field[:name].id.stringify : nil }},
              )
              records.each_with_index { |record, index| record.__prostore_mark_inserted(ids[index]?) }
              records
            end

            # Insert records, or update the rows that have the same values in the
            # `on` fields, all or none (ADR-0021). `on` is the primary key or the
            # fields of a unique index. `update` limits which fields of an existing
            # row change; an empty list keeps the row. Returns the number of
            # written rows. The records themselves do not change: load them again
            # to get their ids.
            def self.upsert_all(records : ::Array(self), on, update = nil) : ::Int64
              unless records.all?(&.__prostore_complete?)
                raise ::Prostore::Error.new("Cannot upsert {{ @type.name }} records that were loaded with `select`")
              end
              ::Prostore::Records.upsert_all(
                ::Prostore.default_connection, prostore_schema,
                __prostore_insert_columns, records.map(&.__prostore_insert_values),
                on: ::Prostore::Records.field_names(on),
                update: update.nil? ? nil : ::Prostore::Records.field_names(update),
              )
            end

            # INSERT (not yet persisted) or UPDATE (already persisted). An UPDATE
            # writes only the fields that have changed (ADR-0022).
            def save : self
              conn = ::Prostore.default_connection

              if !@__prostore_persisted
                values = __prostore_insert_values
                __prostore_mark_inserted(::Prostore::Records.insert(
                  conn.adapter, conn.executor, self.class.prostore_table_name,
                  self.class.__prostore_insert_columns, values,
                  {{ pk_field[:auto_increment] ? pk_field[:name].id.stringify : nil }},
                ))
              else
                pk_value = @{{ pk_field[:name].id }}
                if pk_value.nil?
                  raise ::Prostore::Error.new(
                    "Cannot save {{ @type.name }}: its primary key was not loaded. Include it in `select`."
                  )
                end
                cols = [] of ::String
                vals = [] of ::DB::Any
                current = __prostore_snapshot
                written = [] of ::Int32
                {% for f, position in @type.constant("FIELDS") %}
                  {% unless f[:primary] %}
                    if __prostore_writable?({{ f[:name].id.stringify }}) &&
                       !(@__prostore_stored.known_{{ f[:name].id }}? && ::Prostore::Records.{{ f[:portable_type] == "json" || f[:portable_type].starts_with?("array_") ? "same_json?".id : "same?".id }}(
                         @__prostore_stored.{{ f[:name].id }}, current.{{ f[:name].id }}))
                    written << {{ position }}
                    cols << {{ f[:name].id.stringify }}
                    {% if f[:is_enum] %}
                      vals << ::Prostore::Records.coerce_for_write(@{{ f[:name].id }}, {{ f[:portable_type] }}, {{ f[:enum_naming] }})
                    {% else %}
                      vals << ::Prostore::Records.coerce_for_write(@{{ f[:name].id }}, {{ f[:portable_type] }})
                    {% end %}
                    end
                  {% end %}
                {% end %}

                return self if cols.empty?

                updated = ::Prostore::Records.update(
                  conn.adapter, conn.executor, self.class.prostore_table_name,
                  cols, vals,
                  {{ pk_field[:name].id.stringify }},
                  {% if pk_field[:is_enum] %}
                    ::Prostore::Records.coerce_for_write(pk_value, {{ pk_field[:portable_type] }}, {{ pk_field[:enum_naming] }}),
                  {% else %}
                    ::Prostore::Records.coerce_for_write(pk_value, {{ pk_field[:portable_type] }}),
                  {% end %}
                )
                if updated == 0
                  raise ::Prostore::Error.new(
                    "Cannot save {{ @type.name }}: there is no row with primary key #{pk_value} any more"
                  )
                end
                __prostore_mark_stored(conn, current, written)
              end
              self
            end

            # DELETE the row identified by the instance's PK. Raises if the
            # instance has no PK set (i.e., was never saved).
            def destroy : Nil
              pk_value = @{{ pk_field[:name].id }} ||
                         raise ::Prostore::Error.new("Cannot destroy an unsaved {{ @type.name }} (PK is nil)")
              conn = ::Prostore.default_connection
              ::Prostore::Records.delete(
                conn.adapter, conn.executor, self.class.prostore_table_name,
                {{ pk_field[:name].id.stringify }},
                  {% if pk_field[:is_enum] %}
                    ::Prostore::Records.coerce_for_write(pk_value, {{ pk_field[:portable_type] }}, {{ pk_field[:enum_naming] }}),
                  {% else %}
                    ::Prostore::Records.coerce_for_write(pk_value, {{ pk_field[:portable_type] }}),
                  {% end %}
              )
              @__prostore_persisted = false
            end
          {% end %}
        {% end %}
      end
    end

    # Build a query Builder for the given model class using the default
    # Prostore connection. Used by macro-emitted class methods.
    def self.__prostore_builder_for(model_class : T.class) forall T
      conn = ::Prostore.default_connection
      ::Prostore::Query::Builder(T).new(
        table: model_class.prostore_table_name,
        field_names: model_class.__prostore_field_names,
        materializer: ->(rs : ::DB::ResultSet) { model_class.__prostore_load_from_rs(rs) },
        conn: conn,
        partial_materializer: ->(rs : ::DB::ResultSet, cols : ::Array(::String)) {
          model_class.__prostore_load_partial(rs, cols)
        },
      )
    end
  end
end
