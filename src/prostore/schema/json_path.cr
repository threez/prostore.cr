require "../error"

module Prostore
  module Schema
    # Renders JSON key paths as SQL literals (ADR-0019). A path cannot be a
    # bind parameter: the database only uses an expression index if the query
    # contains the same expression.
    module JSONPath
      extend self

      # `$."user"."email"`, for SQLite's `json_extract`.
      def sqlite(path : Array(String)) : String
        validate!(path)
        literal("$" + path.join { |key| %(."#{key}") })
      end

      # `{"user","email"}`, for PostgreSQL's `#>`.
      def postgres(path : Array(String)) : String
        validate!(path)
        literal("{" + path.join(",") { |key| %("#{key}") } + "}")
      end

      private def validate!(path : Array(String)) : Nil
        raise Prostore::Error.new("JSON path must have at least one key") if path.empty?
        path.each do |key|
          if key.empty? || key.matches?(/["\\\0]/)
            raise Prostore::Error.new("invalid JSON path key #{key.inspect}: must not be empty or contain quotes or backslashes")
          end
        end
      end

      private def literal(text : String) : String
        "'#{text.gsub("'", "''")}'"
      end
    end
  end
end
