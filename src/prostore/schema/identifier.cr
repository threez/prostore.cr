require "digest/sha256"

module Prostore
  module Schema
    # Names of indexes and constraints. PostgreSQL cuts names after 63 bytes
    # without an error, so two long names can become the same one, and a name in
    # the database can differ from the declared one. Long names are therefore
    # shortened here, to a prefix and a hash of the full name.
    module Identifier
      extend self

      MAX_BYTES   = 63
      HASH_LENGTH =  8

      # `name + suffix` if it is short enough. The suffix stays readable.
      def shorten(name : String, suffix : String = "") : String
        full = name + suffix
        return full if full.bytesize <= MAX_BYTES
        hash = Digest::SHA256.hexdigest(full)[0, HASH_LENGTH]
        prefix = cut(name, MAX_BYTES - HASH_LENGTH - 1 - suffix.bytesize)
        "#{prefix}_#{hash}#{suffix}"
      end

      # Whether `live` is what the database made of `name`. Versions before 0.8
      # did not shorten names.
      def same?(name : String, live : String) : Bool
        name == live || cut?(name, live)
      end

      # Whether PostgreSQL has cut `name` to `live`.
      def cut?(name : String, live : String) : Bool
        name.bytesize > MAX_BYTES && cut(name, MAX_BYTES) == live
      end

      # The first bytes of the name, without a partial character at the end.
      private def cut(name : String, bytes : Int32) : String
        name.byte_slice(0, bytes).scrub("")
      end
    end
  end
end
