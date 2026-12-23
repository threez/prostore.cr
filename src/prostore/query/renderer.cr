require "db"
require "../adapter/base"
require "./ast"
require "../sql_expr"

module Prostore
  module Query
    # Render an AST into adapter-specific SQL plus a positional argument
    # list. Placeholder syntax comes from the adapter (`?` for SQLite,
    # `$N` for Postgres) so the same renderer works for both backends.
    module Renderer
      record Rendered, sql : String, args : Array(::DB::Any)

      record Plan,
        predicates : Array(AST::Predicate) = [] of AST::Predicate,
        orderings : Array(AST::Order) = [] of AST::Order,
        joins : Array(AST::Join) = [] of AST::Join,
        limit : Int32? = nil,
        offset : Int32? = nil,
        # `select(:cols)` projection (ADR-0014). When nil, the renderer
        # SELECTs every field declared on the model.
        selected_fields : Array(String)? = nil,
        search : AST::Search? = nil

      def self.render_select(table : String,
                             fields : Array(String),
                             plan : Plan,
                             adapter : Adapter::Base,
                             count_only : Bool = false,
                             exists_only : Bool = false,
                             args : Array(::DB::Any) = [] of ::DB::Any,
                             aggregate : String? = nil) : Rendered
        # Counting has to happen after LIMIT and OFFSET were applied.
        count_page = count_only && !(plan.limit.nil? && plan.offset.nil?)
        # A caller may have bound arguments before this part of the statement.
        param_index = args.size

        next_placeholder = -> {
          param_index += 1
          adapter.placeholder(param_index)
        }

        # A field of this model is qualified, so that it cannot clash with a
        # joined table. Other names may belong to the joined table.
        own_fields = fields.to_set
        column = ->(name : String) {
          own_fields.includes?(name) ? qualified(adapter, table, name) : adapter.quote_ident(name)
        }

        io = IO::Memory.new
        io << "SELECT COUNT(*) FROM (" if count_page
        io << "SELECT "
        # Callers name at most one of the three.
        aggregate = "1" if count_page || exists_only
        aggregate ||= "COUNT(*)" if count_only
        io << (aggregate || select_list(table, plan.selected_fields || fields, adapter))
        io << " FROM " << adapter.quote_ident(table)

        render_joins(io, table, plan.joins, adapter)

        # Rendered before WHERE, because SQLite's part is a join and `?`
        # arguments bind in textual order.
        search = plan.search.try { |spec| render_search(spec, table, adapter, args, next_placeholder) }
        if join = search.try(&.join)
          io << join
        end

        conditions = [] of String
        if condition = search.try(&.condition)
          conditions << condition
        end
        plan.predicates.each { |pred| conditions << render_predicate(pred, args, next_placeholder, adapter, column) }
        io << " WHERE " << conditions.join(" AND ") unless conditions.empty?

        # The order does not change how many rows there are, and PostgreSQL rejects
        # it next to COUNT(*).
        unless aggregate
          order = render_order(plan, table, adapter) || search.try(&.order)
          io << " ORDER BY " << order if order
        end

        limit = plan.limit
        limit = Math.min(limit || 1, 1) if exists_only
        render_page(io, limit, plan.offset, adapter, args, next_placeholder)
        io << ") AS prostore_page" if count_page

        Rendered.new(io.to_s, args)
      end

      # Apply an aggregate to one field. The block gets the quoted column.
      def self.render_aggregate(table : String, fields : Array(String), plan : Plan, adapter : Adapter::Base,
                                field : String, & : String -> String) : Rendered
        if plan.limit.nil? && plan.offset.nil?
          return render_select(table, fields, plan, adapter, aggregate: yield qualified(adapter, table, field))
        end

        # The order decides which rows are on the page, so it stays.
        page = render_select(table, fields, plan.copy_with(selected_fields: [field]), adapter)
        Rendered.new("SELECT #{yield adapter.quote_ident(field)} FROM (#{page.sql}) AS prostore_page", page.args)
      end

      # UPDATE all rows of the plan. An `SQL::Expr` is written as it is.
      def self.render_update(table : String, fields : Array(String), plan : Plan, adapter : Adapter::Base,
                             changes : Hash(String, ::DB::Any | SQL::Expr), primary_key : String?) : Rendered
        args = [] of ::DB::Any
        sets = changes.map do |name, value|
          target = adapter.quote_ident(name)
          next "#{target} = #{value.sql}" if value.is_a?(SQL::Expr)
          args << value
          "#{target} = #{adapter.placeholder(args.size)}"
        end
        sql = "UPDATE #{adapter.quote_ident(table)} SET #{sets.join(", ")}"
        render_target(sql, table, fields, plan, adapter, primary_key, args)
      end

      # DELETE all rows of the plan.
      def self.render_delete(table : String, fields : Array(String), plan : Plan, adapter : Adapter::Base,
                             primary_key : String?) : Rendered
        sql = "DELETE FROM #{adapter.quote_ident(table)}"
        render_target(sql, table, fields, plan, adapter, primary_key, [] of ::DB::Any)
      end

      # Add the condition that selects the rows of the plan. Joins, search and
      # paging are not portable in UPDATE and DELETE, so they go into a subquery.
      private def self.render_target(sql : String, table : String, fields : Array(String), plan : Plan,
                                     adapter : Adapter::Base, primary_key : String?,
                                     args : Array(::DB::Any)) : Rendered
        if plan.joins.empty? && plan.search.nil? && plan.limit.nil? && plan.offset.nil?
          return Rendered.new(sql, args) if plan.predicates.empty?
          next_index = args.size
          next_placeholder = -> {
            next_index += 1
            adapter.placeholder(next_index)
          }
          column = ->(name : String) { qualified(adapter, table, name) }
          conditions = plan.predicates.map { |pred| render_predicate(pred, args, next_placeholder, adapter, column) }
          return Rendered.new("#{sql} WHERE #{conditions.join(" AND ")}", args)
        end

        key = primary_key || raise Prostore::Error.new(
          "#{table} needs a primary key to change rows selected with joins, search, limit or offset")
        rows = render_select(table, fields, plan.copy_with(selected_fields: [key]), adapter, args: args)
        Rendered.new("#{sql} WHERE #{adapter.quote_ident(key)} IN (#{rows.sql})", args)
      end

      private def self.render_joins(io : IO, table : String, joins : Array(AST::Join), adapter : Adapter::Base) : Nil
        joins.each do |join|
          io << " INNER JOIN " << adapter.quote_ident(join.target_table) << " ON "
          conds = join.source_columns.zip(join.target_columns).map do |src, tgt|
            "#{qualified(adapter, table, src)} = #{qualified(adapter, join.target_table, tgt)}"
          end
          io << conds.join(" AND ")
        end
      end

      private def self.select_list(table : String, fields : Array(String), adapter : Adapter::Base) : String
        fields.map { |field| qualified(adapter, table, field) }.join(", ")
      end

      private def self.render_order(plan : Plan, table : String, adapter : Adapter::Base) : String?
        return if plan.orderings.empty?
        plan.orderings.join(", ") do |ordering|
          qualified(adapter, table, ordering.field) + (ordering.desc ? " DESC" : " ASC")
        end
      end

      private def self.render_page(io : IO, limit : Int32?, offset : Int32?, adapter : Adapter::Base,
                                   args : Array(::DB::Any), next_placeholder : -> String) : Nil
        if limit
          io << " LIMIT " << next_placeholder.call
          args << limit.as(::DB::Any)
        elsif offset && (unlimited = adapter.unlimited_clause)
          io << ' ' << unlimited
        end

        if offset
          io << " OFFSET " << next_placeholder.call
          args << offset.as(::DB::Any)
        end
      end

      private def self.render_search(search : AST::Search, table : String, adapter : Adapter::Base,
                                     args : Array(::DB::Any),
                                     next_placeholder : -> String) : Adapter::SearchSQL
        # Nothing to search for matches nothing.
        return Adapter::SearchSQL.new(condition: "1 = 0") if search.terms.empty?
        adapter.render_search(table, search, args, next_placeholder)
      end

      private def self.qualified(adapter : Adapter::Base, table : String, column : String) : String
        "#{adapter.quote_ident(table)}.#{adapter.quote_ident(column)}"
      end

      private def self.db_value(value : AST::Value) : ::DB::Any
        case value
        when AST::EnumValue, ::BigDecimal
          raise Prostore::Error.new("predicate value #{value} was not converted for its column")
        else
          value
        end
      end

      def self.render_predicate(p : AST::Predicate,
                                args : Array(::DB::Any),
                                next_placeholder : -> String,
                                adapter : Adapter::Base,
                                column : String -> String) : String
        case p
        when AST::Eq
          args << db_value(p.value)
          "#{column.call(p.field)} = #{next_placeholder.call}"
        when AST::Cmp
          args << db_value(p.value)
          "#{column.call(p.field)} #{p.op} #{next_placeholder.call}"
        when AST::In
          if p.values.empty?
            "1 = 0" # IN () with empty list: never matches
          else
            placeholders = p.values.map do |v|
              args << db_value(v)
              next_placeholder.call
            end
            "#{column.call(p.field)} IN (#{placeholders.join(", ")})"
          end
        when AST::RangePred
          parts = [] of String
          if low = p.low
            args << db_value(low)
            parts << "#{column.call(p.field)} >= #{next_placeholder.call}"
          end
          if high = p.high
            args << db_value(high)
            op = p.exclusive_high? ? "<" : "<="
            parts << "#{column.call(p.field)} #{op} #{next_placeholder.call}"
          end
          parts.empty? ? "1 = 1" : parts.join(" AND ")
        when AST::IsNull
          "#{column.call(p.field)} IS#{p.negated? ? " NOT" : ""} NULL"
        when AST::Like
          args << p.pattern.as(::DB::Any)
          "#{column.call(p.field)} LIKE #{next_placeholder.call}"
        when AST::JsonEq
          adapter.render_json_eq(column.call(p.field), p.path, p.value, args, next_placeholder)
        when AST::All
          if p.predicates.empty?
            "1 = 1"
          else
            "(" + p.predicates.map { |pred| render_predicate(pred, args, next_placeholder, adapter, column) }.join(" AND ") + ")"
          end
        when AST::Any
          if p.predicates.empty?
            "1 = 0"
          else
            "(" + p.predicates.map { |pred| render_predicate(pred, args, next_placeholder, adapter, column) }.join(" OR ") + ")"
          end
        when AST::Not
          "NOT (" + render_predicate(p.predicate, args, next_placeholder, adapter, column) + ")"
        else
          raise Prostore::Error.new("unknown predicate kind: #{p.class}")
        end
      end
    end
  end
end
