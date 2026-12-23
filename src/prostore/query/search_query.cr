module Prostore
  module Query
    # Parses the text given to `search` (ADR-0018). Adapters turn the terms
    # into their own query syntax, so user input never reaches the FTS5 or
    # tsquery parser as syntax.
    #
    #   word          the word must occur
    #   "two words"   the exact phrase must occur
    #   wor*          a word with this prefix must occur
    module SearchQuery
      extend self

      record Term, text : String, prefix : Bool

      def parse(query : String) : Array(Term)
        terms = [] of Term
        query.delete('\0').scan(/"([^"]*)"(\*?)|([^\s"]+)/) do |match|
          if phrase = match[1]?
            text = phrase
            prefix = match[2]? == "*"
          else
            word = match[3]
            text = word.rstrip('*')
            prefix = word.ends_with?('*')
          end
          # Punctuation alone has nothing to search for.
          terms << Term.new(text, prefix) if text.matches?(/[\p{L}\p{N}]/)
        end
        terms
      end
    end
  end
end
