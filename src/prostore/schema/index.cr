module Prostore
  module Schema
    # An index declaration (ADR-0005).
    #
    # `name` is the resolved index name in the live database — derived by
    # default from `<table>_<columns>_idx`, or set explicitly via the `name:`
    # option. The tag is the stable identity; the name is a label that can
    # change freely.
    #
    # `kind` is one of:
    #   - `"btree"`  — a plain index (`index`)
    #   - `"search"` — a full-text index in `language` (`search_index`, ADR-0018)
    #   - `"json"`   — an index on the value at `path` (`json_index`, ADR-0019)
    record Index,
      tag : Int32,
      name : String,
      columns : Array(String),
      unique : Bool,
      where_sql : String?,
      kind : String = "btree",
      language : String? = nil,
      path : Array(String)? = nil do
      def btree? : Bool
        kind == "btree"
      end

      def search? : Bool
        kind == "search"
      end

      def json? : Bool
        kind == "json"
      end
    end
  end
end
