module Prostore
  module Schema
    # The column names in the condition of a partial index (`where:`).
    #
    # This is not an SQL parser. It finds the words that can be a column and skips
    # literals, comments, functions, types and the most common keywords. The
    # validator and the executor use the same rules, so a condition that is
    # misread is refused with an error and never stored wrongly.
    module Condition
      extend self

      private TOKEN = /
          [eE]'(?:[^'\\]|\\.|'')*+'                          # string with escapes
        | '(?:[^']|'')*+'                                    # string
        | \$([\p{L}\p{N}_]*)\$.*?\$\1\$                      # dollar-quoted string
        | --[^\n]*                                           # comments
        | \/\*.*?\*\/
        | (?:::|\b(?:AS|COLLATE)\b)\s*"?[\p{L}\p{N}_.]+"?    # type or collation
        | \d[\p{L}\p{N}_.]*                                  # number
        | (?<name>"(?:[^"]|"")*+"
                | `(?:[^`]|``)*+`
                | \[[\p{L}_][\p{L}\p{N}_$]*\]
                | [\p{L}_][\p{L}\p{N}_$]*+)
          (?!\s*[('.])                                       # function, typed literal, table
        | [\p{L}_][\p{L}\p{N}_$]*+                           # any other word
      /xmi

      private KEYWORDS = %w[and between case else end false glob in is isnull like not notnull null or then true when]

      # `sql` with the columns named as in `names` (old name => new name). All
      # names are replaced at once, so they can also be swapped.
      def rename(sql : String, names : Hash(String, String)) : String
        return sql if names.empty?
        names = names.transform_keys(&.downcase)
        replace_columns(sql) do |text, name|
          renamed = names[name.downcase]?
          next text if renamed.nil?
          # Quoted, because the new name may be a keyword.
          text.starts_with?('[') ? "[#{renamed}]" : quote(renamed)
        end
      end

      # Whether both are the same condition, regardless of how columns are quoted.
      def same?(one : String?, other : String?) : Bool
        return one == other if one.nil? || other.nil?
        one == other || normalize(one) == normalize(other)
      end

      private def normalize(sql : String) : String
        replace_columns(sql) { |_, name| quote(name.downcase) }
      end

      private def replace_columns(sql : String, & : String, String -> String) : String
        sql.gsub(TOKEN) do |text, match|
          name = match["name"]?
          next text if name.nil? || KEYWORDS.includes?(name.downcase)
          yield text, unquote(name)
        end
      end

      private def unquote(name : String) : String
        case quote = name[0]
        when '"', '`' then name[1..-2].gsub("#{quote}#{quote}", quote)
        when '['      then name[1..-2]
        else               name
        end
      end

      private def quote(name : String) : String
        %("#{name.gsub('"', "\"\"")}")
      end
    end
  end
end
