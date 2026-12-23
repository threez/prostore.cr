require "db"
require "uuid"
require "big"
require "json"
require "../schema"
require "./search_query"

module Prostore
  module Query
    # Query AST nodes — pure data, no runtime behavior.
    #
    # The Builder constructs these; the Renderer walks them to emit SQL.
    # Predicates form a tree (And/Or/Not are recursive); leaf predicates
    # (Eq, Cmp, In, Range, IsNull, Like) reference a column name and value.
    module AST
      # An enum member in a predicate. Its stored form depends on the column, so
      # the builder converts it.
      record EnumValue, name : String, value : Int64, type : String

      # A comparison value. The builder turns it into a `DB::Any`.
      alias Value = ::DB::Any | EnumValue | ::BigDecimal

      def self.value(value : ::Enum) : Value
        EnumValue.new(value.to_s, value.to_i64, value.class.name)
      end

      def self.value(value : ::BigDecimal) : Value
        value
      end

      def self.value(value : ::UUID) : Value
        value.to_s
      end

      def self.value(value : ::JSON::Any) : Value
        value.to_json
      end

      def self.value(value) : Value
        value.as(::DB::Any)
      end

      def self.values(values : Array) : Array(Value)
        values.map { |element| value(element).as(Value) }
      end

      abstract class Predicate
      end

      class Eq < Predicate
        getter field : String
        getter value : Value

        def initialize(@field, @value)
        end
      end

      class Cmp < Predicate
        getter field : String
        getter op : String # "<", "<=", ">", ">=", "!="
        getter value : Value

        def initialize(@field, @op, @value)
        end
      end

      class In < Predicate
        getter field : String
        getter values : Array(Value)

        def initialize(@field, @values)
        end
      end

      class RangePred < Predicate
        getter field : String
        getter low : Value
        getter high : Value
        getter? exclusive_high : Bool

        def initialize(@field, @low, @high, @exclusive_high = false)
        end
      end

      class IsNull < Predicate
        getter field : String
        getter? negated : Bool

        def initialize(@field, @negated = false)
        end
      end

      class Like < Predicate
        getter field : String
        getter pattern : String

        def initialize(@field, @pattern)
        end
      end

      # The value at a key path of a JSON column equals `value` (ADR-0019).
      class JsonEq < Predicate
        alias Value = String | Int64 | Float64 | Bool?

        getter field : String
        getter path : Array(String)
        getter value : Value

        def initialize(@field, @path, @value : Value)
        end
      end

      class All < Predicate
        getter predicates : Array(Predicate)

        def initialize(@predicates)
        end
      end

      class Any < Predicate
        getter predicates : Array(Predicate)

        def initialize(@predicates)
        end
      end

      class Not < Predicate
        getter predicate : Predicate

        def initialize(@predicate)
        end
      end

      record Order, field : String, desc : Bool

      # Full-text search on a search index (ADR-0018).
      record Search,
        index : Schema::Index,
        primary_key : String,
        terms : Array(SearchQuery::Term)

      record Join,
        target_table : String,
        source_columns : Array(String),
        target_columns : Array(String)
    end
  end
end
