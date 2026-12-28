require "db"
require "../connection"
require "./ast"
require "./predicates"
require "./renderer"

module Prostore
  module Query
    # Chainable query builder. Each chained call returns a new builder with
    # one extra clause; the original is unchanged. Materialization happens
    # via `to_a`, `each`, `first`, `count`, etc.
    #
    # Generic over `T` (the model instance type the builder yields). The
    # macro `query :name, ->(...) { ... }` emits a class method that
    # constructs a Builder(self) and runs the lambda body inside a
    # `with builder` block, so `where(...)`, `order_by(...)` etc. inside
    # the lambda dispatch to the builder.
    class Builder(T)
      getter table : String
      getter field_names : Array(String)
      getter conn : Connection

      def initialize(@table : String,
                     @field_names : Array(String),
                     @materializer : DB::ResultSet -> T,
                     @conn : Connection,
                     @plan : Renderer::Plan = Renderer::Plan.new,
                     @partial_materializer : (DB::ResultSet, Array(String) -> T)? = nil)
      end

      def adapter : Adapter::Base
        @conn.adapter
      end

      # Looked up for every query, because the builder may be older than the
      # transaction it runs in.
      def db : Adapter::Base::Executor
        @conn.executor
      end

      # Inside-block builder for the macro-emitted class methods. The
      # `with builder yield` makes naked `where(...)` etc. inside the
      # lambda body resolve to instance methods on the builder.
      def in_query(&)
        with self yield
      end

      # ----- predicate adders -----

      def where(**kwargs) : Builder(T)
        new_preds = @plan.predicates.dup
        kwargs.each do |k, v|
          new_preds << build_predicate(k.to_s, v)
        end
        with_plan(@plan.copy_with(predicates: new_preds))
      end

      def where(predicate : AST::Predicate) : Builder(T)
        new_preds = @plan.predicates.dup << resolve(predicate)
        with_plan(@plan.copy_with(predicates: new_preds))
      end

      # ----- full-text search -----

      # Rows matching `query` in a `search_index`, best match first unless
      # `order_by` is given (ADR-0018). All words must occur; `"two words"`
      # matches a phrase and `wor*` a prefix. `index` is the tag to use when the
      # model declares several search indexes.
      def search(query : String, index : Int32? = nil) : Builder(T)
        raise Prostore::Error.new("search can be used only once per query") if @plan.search
        schema = T.prostore_schema
        candidates = schema.indexes.select { |idx| idx.search? && (index.nil? || idx.tag == index) }
        if candidates.size != 1
          problem = candidates.empty? ? "no matching search_index" : "several search indexes; pass `index: <tag>`"
          raise Prostore::Error.new("Cannot search #{@table}: #{problem}")
        end
        pk = schema.primary_key || raise Prostore::Error.new("Cannot search #{@table}: no primary key")
        with_plan(@plan.copy_with(search: AST::Search.new(candidates.first, pk.name, SearchQuery.parse(query))))
      end

      # ----- ordering / paging -----

      def order_by(field : Symbol | String, desc : Bool = false) : Builder(T)
        new_orderings = @plan.orderings.dup << AST::Order.new(field.to_s, desc)
        with_plan(@plan.copy_with(orderings: new_orderings))
      end

      def limit(n : Int32) : Builder(T)
        with_plan(@plan.copy_with(limit: n))
      end

      def offset(n : Int32) : Builder(T)
        with_plan(@plan.copy_with(offset: n))
      end

      # Project only the named columns in the resulting SELECT (ADR-0014).
      # Materialized instances will have only the projected fields populated;
      # other ivars stay nil and accessing a non-projected non-nullable field
      # raises (per the model's standard accessor semantics).
      def select(*fields : Symbol | String) : Builder(T)
        names = fields.to_a.map(&.to_s)
        with_plan(@plan.copy_with(selected_fields: names))
      end

      # ----- joins -----

      # Explicit join with caller-supplied source/target column lists.
      def joins(target_table : String,
                source_columns : Array(String),
                target_columns : Array(String)) : Builder(T)
        new_joins = @plan.joins.dup << AST::Join.new(target_table, source_columns, target_columns)
        with_plan(@plan.copy_with(joins: new_joins))
      end

      # FK-resolved join. Looks for a foreign key linking `T` (the source
      # model) and `target_class`. If multiple FKs exist between the two,
      # `fk_tag` disambiguates.
      #
      # Resolution rules:
      #   1. FK on the *target* references the *source* (e.g., `User.joins(Order)`
      #      where Order has `foreign_key … references: User`):
      #        ON source.pk = target.fk_columns
      #   2. FK on the *source* references the *target* (e.g., `Order.joins(User)`):
      #        ON source.fk_columns = target.pk
      #   3. Neither found → raise `Prostore::Error`.
      def joins(target_class : Prostore::Model.class, fk_tag : Int32? = nil) : Builder(T)
        source_schema = T.prostore_schema
        target_schema = target_class.prostore_schema

        target_to_source = target_schema.foreign_keys.select do |fk|
          fk.references_table == source_schema.table_name && (fk_tag.nil? || fk.tag == fk_tag)
        end

        source_to_target = source_schema.foreign_keys.select do |fk|
          fk.references_table == target_schema.table_name && (fk_tag.nil? || fk.tag == fk_tag)
        end

        total = target_to_source.size + source_to_target.size
        if total > 1 && fk_tag.nil?
          raise Prostore::Error.new(
            "Ambiguous join between #{source_schema.table_name} and " \
            "#{target_schema.table_name}: #{total} foreign keys exist. " \
            "Pass `fk_tag: <tag>` to disambiguate."
          )
        end

        if fk = target_to_source.first?
          src_pk = source_schema.primary_key.try(&.name) ||
                   raise Prostore::Error.new("Source #{source_schema.table_name} has no primary key for FK join")
          src_cols = fk.references_columns.empty? ? [src_pk] : fk.references_columns
          return joins(target_schema.table_name, src_cols, fk.columns)
        end

        if fk = source_to_target.first?
          tgt_pk = target_schema.primary_key.try(&.name) ||
                   raise Prostore::Error.new("Target #{target_schema.table_name} has no primary key for FK join")
          tgt_cols = fk.references_columns.empty? ? [tgt_pk] : fk.references_columns
          return joins(target_schema.table_name, fk.columns, tgt_cols)
        end

        raise Prostore::Error.new(
          "No foreign key found between #{source_schema.table_name} and " \
          "#{target_schema.table_name}. Either declare a `foreign_key` on one " \
          "side or use `joins(table, src_cols, tgt_cols)`."
        )
      end

      # ----- materialization -----

      def to_a : Array(T)
        rendered = Renderer.render_select(@table, @field_names, @plan, adapter)
        out = [] of T
        db.query_each(rendered.sql, args: rendered.args) do |rs|
          out << materialize(rs)
        end
        out
      end

      def each(&) : Nil
        # A connection can only run the next statement after all rows are read. In
        # a transaction the block has to use the same connection, so read first.
        if @conn.in_transaction?
          to_a.each { |record| yield record }
          return
        end

        rendered = Renderer.render_select(@table, @field_names, @plan, adapter)
        db.query_each(rendered.sql, args: rendered.args) do |rs|
          yield materialize(rs)
        end
      end

      # Yield all rows in the order of the primary key, reading `batch_size` of
      # them at a time. Only one batch is in memory, also in a transaction, and no
      # connection is in use while the block runs, so it can change the rows.
      def find_each(batch_size : Int32 = 1000, & : T ->) : Nil
        raise ArgumentError.new("batch_size must be positive") if batch_size < 1
        key = primary_key || raise Prostore::Error.new("find_each needs a primary key on #{@table}")
        unless @plan.orderings.empty? && @plan.limit.nil? && @plan.offset.nil?
          raise Prostore::Error.new("find_each goes through all rows by primary key: remove order_by, limit and offset")
        end
        if (selected = @plan.selected_fields) && !selected.includes?(key)
          raise Prostore::Error.new("find_each needs the primary key: add :#{key} to `select`")
        end

        page = order_by(key).limit(batch_size)
        batch = page.to_a
        until batch.empty?
          # Read before the block can change the record.
          last = batch.last.__prostore_key
          full = batch.size == batch_size
          batch.concat(rest_of(key, last, batch)) if full && !@plan.joins.empty?
          batch.each { |record| yield record }
          break unless full
          batch = page.compare_key(key, ">", last).to_a
        end
      end

      # A join can return a row several times. Those that did not fit into the
      # batch would be skipped by the next one.
      private def rest_of(key : String, last : ::DB::Any, batch : Array(T)) : Array(T)
        seen = batch.count { |record| record.__prostore_key == last }
        compare_key(key, "=", last).offset(seen).to_a
      end

      # `value` is already in the form the column stores.
      protected def compare_key(key : String, op : String, value : ::DB::Any) : Builder(T)
        predicates = @plan.predicates.dup << AST::Cmp.new(key, op, value)
        with_plan(@plan.copy_with(predicates: predicates))
      end

      private def materialize(rs : DB::ResultSet) : T
        if cols = @plan.selected_fields
          if pm = @partial_materializer
            pm.call(rs, cols)
          else
            raise Prostore::Error.new("`select` is in use but the model didn't supply a partial materializer")
          end
        else
          @materializer.call(rs)
        end
      end

      def first : T?
        limit(1).to_a.first?
      end

      def first! : T
        first || raise Prostore::Error.new("expected one row from #{@table}, got none")
      end

      def count : Int64
        rendered = Renderer.render_select(@table, @field_names, @plan, adapter, count_only: true)
        db.scalar(rendered.sql, args: rendered.args).as(Int64 | Int32).to_i64
      end

      def empty? : Bool
        !exists?
      end

      def exists? : Bool
        rendered = Renderer.render_select(@table, @field_names, @plan, adapter, exists_only: true)
        found = false
        db.query_each(rendered.sql, args: rendered.args) { found = true }
        found
      end

      # ----- single values -----

      # The values of one field: `User.all.pluck(:email, as: String)`. A nullable
      # field needs a nilable type, such as `as: String?`.
      def pluck(field : Symbol | String, as type : V.class) : Array(V) forall V
        definition = field_definition(field)
        plan = @plan.copy_with(selected_fields: [definition.name])
        rendered = Renderer.render_select(@table, @field_names, plan, adapter)
        values = [] of V
        db.query_each(rendered.sql, args: rendered.args) do |rs|
          values << Records.read_value(rs, type, definition)
        end
        values
      end

      # The smallest value of a field, nil if there is none.
      def min(field : Symbol | String, as type : V.class) : V? forall V
        extreme("MIN", field, type)
      end

      # The largest value of a field, nil if there is none.
      def max(field : Symbol | String, as type : V.class) : V? forall V
        extreme("MAX", field, type)
      end

      # The sum of a numeric field, 0 if there are no values.
      def sum(field : Symbol | String, as type : V.class) : V forall V
        {% unless V < Int || V < Float || V == BigDecimal %}
          {% raise "sum needs an integer type, a float type or BigDecimal for `as:`, not #{V}" %}
        {% end %}
        definition = numeric_field(field, "sum")
        if definition.portable_type == "decimal" && !adapter.orders_decimals?
          raise Prostore::Error.new(
            "Cannot sum #{@table}.#{definition.name}: SQLite stores decimals as text and would add them as " \
            "floating-point numbers. Use `pluck(:#{definition.name}, as: BigDecimal).sum`")
        end
        # PostgreSQL returns NUMERIC for the sum of BIGINT.
        integer = !definition.portable_type.in?("decimal", "float32", "float64")
        total = aggregate(definition, type) do |column|
          integer ? "CAST(SUM(#{column}) AS BIGINT)" : "SUM(#{column})"
        end
        total || V.new(0)
      end

      # The average of a numeric field, nil if there are no values.
      def avg(field : Symbol | String) : Float64?
        aggregate(numeric_field(field, "avg"), Float64) { |column| "CAST(AVG(#{column}) AS DOUBLE PRECISION)" }
      end

      # ----- bulk writes -----

      # Set columns of all matching rows with one statement and return how many
      # there were (ADR-0021). Values are converted like in `save`;
      # `SQL.expr("n + 1")` is written as it is.
      def update_all(**values) : Int64
        raise ArgumentError.new("update_all needs at least one field") if values.empty?
        changes = {} of String => ::DB::Any | SQL::Expr
        values.each do |name, value|
          field = name.to_s
          unless @field_names.includes?(field)
            raise Prostore::Error.new("Cannot update #{@table}: it has no field #{field}")
          end
          changes[field] = value.is_a?(SQL::Expr) ? value : column_value(field, value)
        end
        run(Renderer.render_update(@table, @field_names, @plan, adapter, changes, primary_key))
      end

      # Delete all matching rows with one statement and return how many there
      # were (ADR-0021).
      def delete_all : Int64
        run(Renderer.render_delete(@table, @field_names, @plan, adapter, primary_key))
      end

      # ----- internals -----

      # Types without an order that both databases support, or whose stored form
      # is ordered differently from the values.
      private UNORDERED = %w[bool uuid json bytes enum_string]

      private def extreme(function : String, field : Symbol | String, type : V.class) : V? forall V
        definition = field_definition(field)
        portable_type = definition.portable_type
        if portable_type.in?(UNORDERED) || portable_type.starts_with?("array_") ||
           (portable_type == "decimal" && !adapter.orders_decimals?)
          raise Prostore::Error.new(
            "Cannot use #{function} on #{@table}.#{definition.name}: the database cannot order " \
            "#{portable_type} values correctly")
        end
        aggregate(definition, type) { |column| "#{function}(#{column})" }
      end

      private def aggregate(definition : Schema::Field, type : V.class, & : String -> String) : V? forall V
        rendered = Renderer.render_aggregate(@table, @field_names, @plan, adapter, definition.name) do |column|
          yield column
        end
        result = nil
        db.query_each(rendered.sql, args: rendered.args) do |rs|
          result = Records.read_value(rs, V?, definition)
        end
        result
      end

      private def numeric_field(field : Symbol | String, function : String) : Schema::Field
        definition = field_definition(field)
        return definition if definition.portable_type.matches?(/\A(int|uint|float|decimal)/)
        raise Prostore::Error.new("Cannot use #{function} on #{@table}.#{definition.name}: it is not a number")
      end

      private def field_definition(field : Symbol | String) : Schema::Field
        name = field.to_s
        T.prostore_schema.fields.find { |candidate| candidate.name == name } ||
          raise Prostore::Error.new("#{@table} has no field #{name}")
      end

      private def run(rendered : Renderer::Rendered) : Int64
        db.exec(rendered.sql, args: rendered.args).rows_affected
      end

      private def primary_key : String?
        T.prostore_schema.primary_key.try(&.name)
      end

      private def column_value(field : String, value) : ::DB::Any
        value.is_a?(Array) ? value.to_json : bind(field, AST.value(value))
      end

      private def with_plan(plan : Renderer::Plan) : Builder(T)
        Builder(T).new(@table, @field_names, @materializer, @conn, plan, @partial_materializer)
      end

      private def build_predicate(field : String, value) : AST::Predicate
        predicate = case value
                    when Nil
                      AST::IsNull.new(field)
                    when ::Range
                      AST::RangePred.new(field, AST.value(value.begin), AST.value(value.end), value.excludes_end?)
                    when Array
                      AST::In.new(field, AST.values(value))
                    when AST::Predicate
                      value
                    else
                      AST::Eq.new(field, AST.value(value))
                    end
        resolve(predicate)
      end

      # Convert the values of a predicate to the form the column stores, the way
      # `save` does. Only the builder knows the model, `Q` does not.
      private def resolve(predicate : AST::Predicate) : AST::Predicate
        case predicate
        when AST::Eq
          AST::Eq.new(predicate.field, bind(predicate.field, predicate.value))
        when AST::Cmp
          ordered = predicate.op != "!="
          AST::Cmp.new(predicate.field, predicate.op, bind(predicate.field, predicate.value, ordered))
        when AST::In
          AST::In.new(predicate.field, predicate.values.map { |value| bind(predicate.field, value).as(AST::Value) })
        when AST::RangePred
          AST::RangePred.new(predicate.field, bind(predicate.field, predicate.low, ordered: true),
            bind(predicate.field, predicate.high, ordered: true), predicate.exclusive_high?)
        when AST::All
          AST::All.new(predicate.predicates.map { |nested| resolve(nested).as(AST::Predicate) })
        when AST::Any
          AST::Any.new(predicate.predicates.map { |nested| resolve(nested).as(AST::Predicate) })
        when AST::Not
          AST::Not.new(resolve(predicate.predicate))
        else
          predicate
        end
      end

      private def bind(field : String, value : AST::Value, ordered : Bool = false) : ::DB::Any
        case value
        when AST::EnumValue
          bind_enum(field, value)
        when ::BigDecimal
          if ordered && !adapter.orders_decimals?
            raise Prostore::Error.new(
              "Cannot compare #{@table}.#{field} by size with a BigDecimal: SQLite stores decimals " \
              "as text and would compare them alphabetically"
            )
          end
          value.to_s
        when Int, Float, String
          # SQLite compares the text.
          return value if ordered || adapter.orders_decimals? || !decimal?(field)
          Records.decimal_text(value.to_s) || value
        else
          value
        end
      end

      private def decimal?(field : String) : Bool
        T.prostore_schema.fields.any? { |candidate| candidate.name == field && candidate.portable_type == "decimal" }
      end

      # Enum members are bound as the wire name for `enum_string` columns and as
      # the integer for `enum_int` columns (ADR-0016/0017).
      private def bind_enum(field : String, value : AST::EnumValue) : ::DB::Any
        schema_field = T.prostore_schema.fields.find { |candidate| candidate.name == field }
        case schema_field.try(&.portable_type)
        when "enum_int"
          value.value
        when "enum_string"
          member = schema_field.try(&.enum_members).try(&.find { |candidate| candidate.name == value.name })
          member ? member.wire_name : value.name
        else
          raise Prostore::Error.new(
            "cannot compare #{@table}.#{field} with enum value #{value.type}.#{value.name}: " \
            "the column is not an enum column"
          )
        end
      end
    end
  end
end
