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

      # Whether the condition of an index in the database is still the declared
      # one. Ignores spaces, comments, outer parentheses and the case of words.
      #
      # Versions before 0.11 did not update the condition when a column was
      # renamed. A name in `declared` that is not in `columns` says nothing, so
      # it counts as equal. Without `columns`, all names have to match.
      def equivalent?(declared : String?, live : String?, columns : Array(String)? = nil) : Bool
        return declared == live if declared.nil? || live.nil?
        known = columns.try(&.map(&.downcase))
        left = words(declared)
        right = words(live)
        left.size == right.size && left.zip(right).all? do |(one, other)|
          one == other || (one[:column] && !known.nil? && !known.includes?(one[:text]))
        end
      end

      private def words(sql : String) : Array({text: String, column: Bool})
        words = [] of {text: String, column: Bool}
        position = 0
        add_symbols = ->(text : String) do
          text.each_char { |char| words << {text: char.to_s, column: false} unless char.whitespace? }
        end
        sql.scan(TOKEN) do |match|
          add_symbols.call(sql[position...match.begin])
          position = match.end
          text = match[0]
          name = match["name"]?
          if name && !KEYWORDS.includes?(name.downcase)
            words << {text: unquote(name).downcase, column: true}
          elsif !text.starts_with?("--") && !text.starts_with?("/*")
            literal = text.includes?('\'') || text.includes?('"') || text.starts_with?('$')
            words << {text: literal ? text : text.downcase, column: false}
          end
        end
        add_symbols.call(sql[position..])
        while enclosed?(words)
          words = words[1..-2]
        end
        words
      end

      # Whether the first parenthesis is closed by the last one.
      private def enclosed?(words : Array({text: String, column: Bool})) : Bool
        return false unless words.size > 2 && words.first[:text] == "("
        depth = 0
        closing = words.index do |word|
          depth += 1 if word[:text] == "("
          depth -= 1 if word[:text] == ")"
          depth == 0
        end
        closing == words.size - 1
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
