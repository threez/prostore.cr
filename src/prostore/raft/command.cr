require "./sqlite"

module Prostore
  module Raft
    # :nodoc:
    # One transaction, as it is stored in the log of raft.
    #
    # It is based on version `base` of the database and creates the next one. A
    # node whose copy has another version skips it. So a command that is applied
    # again after a restart, or that was proposed twice, has no effect.
    class Command
      FORMAT  = IO::ByteFormat::BigEndian
      VERSION = 1_u8

      # What a parameter of a statement can be in SQLite.
      alias Value = Int64 | Float64 | String | Bytes?

      # A statement that every node runs itself: changes of the schema and of
      # full-text tables, which are not made of rows.
      record Statement, sql : String, args : Array(Value)

      # Changed rows or a statement.
      alias Segment = Bytes | Statement

      # Chosen by the writer, to recognise its own transaction.
      getter id : UInt64
      # The history that the database belongs to. Chosen by the first command.
      getter lineage : UInt64
      getter base : UInt64
      # `State#origin` of the writer, if `base` is 0.
      getter origin : String
      # Whether the statements need the actions of foreign keys.
      getter? foreign_keys : Bool
      getter segments : Array(Segment)
      # The complete table `sqlite_sequence`, if it changed.
      getter sequences : Array({String, Int64})?

      def initialize(@id, @lineage, @base, @segments, @sequences = nil, @foreign_keys = false, @origin = "")
      end

      def to_slice : Bytes
        io = IO::Memory.new
        io.write_byte(VERSION)
        io.write_bytes(@id, FORMAT)
        io.write_bytes(@lineage, FORMAT)
        io.write_bytes(@base, FORMAT)
        write(io, @origin)
        write(io, @foreign_keys)
        sequences = @sequences
        write(io, !sequences.nil?)
        if sequences
          io.write_bytes(sequences.size, FORMAT)
          sequences.each do |name, value|
            write(io, name)
            io.write_bytes(value, FORMAT)
          end
        end
        io.write_bytes(@segments.size, FORMAT)
        @segments.each { |segment| write_segment(io, segment) }
        io.to_slice
      end

      def self.from_slice(data : Bytes) : Command
        io = IO::Memory.new(data, writable: false)
        version = io.read_byte
        unless version == VERSION
          raise Error.new("Command has format #{version}, but this version of prostore only knows #{VERSION}: update all nodes")
        end
        id, lineage, base = {number(io), number(io), number(io)}
        origin = String.new(bytes(io))
        foreign_keys = io.read_byte == 1
        sequences = if io.read_byte == 1
                      Array.new(io.read_bytes(Int32, FORMAT)) { {String.new(bytes(io)), io.read_bytes(Int64, FORMAT)} }
                    end
        segments = Array(Segment).new(io.read_bytes(Int32, FORMAT)) { read_segment(io) }
        new(id, lineage, base, segments, sequences, foreign_keys, origin)
      end

      private def write_segment(io : IO, segment : Segment) : Nil
        case segment
        in Bytes
          io.write_byte(0_u8)
          write(io, segment)
        in Statement
          io.write_byte(1_u8)
          write(io, segment.sql)
          io.write_bytes(segment.args.size, FORMAT)
          segment.args.each { |value| write_value(io, value) }
        end
      end

      private def self.read_segment(io : IO) : Segment
        return bytes(io) if io.read_byte == 0
        sql = String.new(bytes(io))
        Statement.new(sql, Array(Value).new(io.read_bytes(Int32, FORMAT)) { read_value(io) })
      end

      private def write_value(io : IO, value : Value) : Nil
        case value
        in Nil
          io.write_byte(0_u8)
        in Int64
          io.write_byte(1_u8)
          io.write_bytes(value, FORMAT)
        in Float64
          io.write_byte(2_u8)
          io.write_bytes(value, FORMAT)
        in String
          io.write_byte(3_u8)
          write(io, value)
        in Bytes
          io.write_byte(4_u8)
          write(io, value)
        end
      end

      private def self.read_value(io : IO) : Value
        case type = io.read_byte
        when 0 then nil
        when 1 then io.read_bytes(Int64, FORMAT)
        when 2 then io.read_bytes(Float64, FORMAT)
        when 3 then String.new(bytes(io))
        when 4 then bytes(io)
        else        raise Error.new("Command has a value of unknown type #{type}")
        end
      end

      private def write(io : IO, value : Bool) : Nil
        io.write_byte(value ? 1_u8 : 0_u8)
      end

      private def write(io : IO, value : String | Bytes) : Nil
        io.write_bytes(value.bytesize, FORMAT)
        io.write(value.to_slice)
      end

      private def self.number(io : IO) : UInt64
        io.read_bytes(UInt64, FORMAT)
      end

      private def self.bytes(io : IO) : Bytes
        data = Bytes.new(io.read_bytes(Int32, FORMAT))
        io.read_fully(data)
        data
      end
    end
  end
end
