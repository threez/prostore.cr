require "big"
require "json"
require "uuid"
require "pg"
require "./column_types"
require "../adapter/live_state"
require "../schema/enum_member"

module Prostore
  module Browse
    # Enum metadata of a column, from the bookkeeping table.
    record EnumColumn,
      members : Array(Schema::EnumMember),
      is_flags : Bool

    # Converts between database values and the texts that a person sees and edits.
    module Values
      extend self

      # The text is not a value of the column. The message is meant for the field.
      class Invalid < Exception
      end

      TIME_FORMATS = begin
        times = ["%H:%M:%S.%N", "%H:%M:%S", "%H:%M"]
        dates = times.flat_map { |time| ["%Y-%m-%d #{time}", "%Y-%m-%dT#{time}"] }
        dates.flat_map { |format| [format, "#{format}%z", "#{format} %z"] } << "%Y-%m-%d"
      end

      # Binary values are shown as hex and times in UTC.
      def display(value) : String?
        case value
        when Nil              then nil
        when Bytes            then value.hexstring
        when Time             then display_time(value.to_utc)
        when JSON::PullParser then JSON::Any.new(value).to_json
        when JSON::Any        then value.to_json
        else                       value.to_s
        end
      end

      private def display_time(time : Time) : String
        text = time.to_s("%Y-%m-%d %H:%M:%S")
        return text if time.nanosecond == 0
        "#{text}.#{time.to_s("%6N").rstrip('0')}"
      end

      # What to store for `text`. Raises `Invalid`. An empty text is NULL if the
      # column allows it, except in columns for free text, where it is a value.
      def convert(text : String?, column : Adapter::LiveColumn, portable : String?,
                  enum_column : EnumColumn? = nil) : ::DB::Any
        type = column.type_text
        if text.nil?
          raise Invalid.new("needs a value") unless column.nullable
          return
        end
        return text if text?(portable, type) && enum_column.nil?

        text = text.strip
        if text.empty? && !ColumnTypes.binary?(portable, type)
          raise Invalid.new("needs a value") unless column.nullable
          return
        end
        return convert_enum(text, portable, enum_column) if enum_column
        convert_typed(text, portable, type)
      end

      # The value to compare a key column with. Not checked, because a wrong key
      # simply finds nothing.
      def key(text : String, portable : String?, type : String) : ::DB::Any
        if ColumnTypes.binary?(portable, type)
          ColumnTypes.parse_hex(text) || text
        elsif type.downcase == "timestamp with time zone"
          parse_time?(text) || text
        else
          text
        end
      end

      def parse_time?(text : String) : Time?
        TIME_FORMATS.each do |format|
          return Time.parse(text, format, Time::Location::UTC).to_utc
        rescue Time::Format::Error | ArgumentError
          next
        end
      end

      # Whether every text is a valid value.
      def text?(portable : String?, type : String) : Bool
        return portable == "string" if portable
        !(ColumnTypes.binary?(nil, type) || ColumnTypes.bool?(nil, type) || ColumnTypes.numeric?(nil, type) ||
          ColumnTypes.time?(nil, type) || ColumnTypes.json?(nil, type) || ColumnTypes.uuid?(nil, type))
      end

      private def convert_typed(text : String, portable : String?, type : String) : ::DB::Any
        if ColumnTypes.binary?(portable, type)
          ColumnTypes.parse_hex(text) || raise Invalid.new("invalid hex — expected pairs of 0-9 a-f")
        elsif ColumnTypes.bool?(portable, type)
          convert_bool(text)
        elsif ColumnTypes.int?(portable, type)
          convert_int(text, portable)
        elsif ColumnTypes.float?(portable, type)
          text.to_f64?.try { |number| number if number.finite? } || raise Invalid.new("invalid number")
        elsif ColumnTypes.decimal?(portable, type)
          convert_decimal(text, portable, type)
        elsif ColumnTypes.time?(portable, type)
          convert_time(text, portable, type)
        elsif ColumnTypes.uuid?(portable, type)
          UUID.parse?(text).try(&.to_s) || raise Invalid.new("invalid UUID")
        elsif ColumnTypes.json?(portable, type)
          convert_json(text, portable)
        else
          text
        end
      end

      private def convert_bool(text : String) : Bool
        case text.downcase
        when "true", "yes", "1", "t", "on"  then true
        when "false", "no", "0", "f", "off" then false
        else                                     raise Invalid.new("expected yes or no")
        end
      end

      private def convert_int(text : String, portable : String?) : Int64
        number = text.to_i64? || raise Invalid.new("invalid integer")
        if portable == "int32" && !(Int32::MIN <= number <= Int32::MAX)
          raise Invalid.new("must be between #{Int32::MIN} and #{Int32::MAX}")
        end
        number
      end

      # Kept as text, which has no limit on the number of digits. In prostore's
      # own columns on SQLite it is the text that `save` writes.
      private def convert_decimal(text : String, portable : String?, type : String) : String
        text.matches?(/\A[+-]?(\d+(\.\d*)?|\.\d+)([eE][+-]?\d{1,4})?\z/) || raise Invalid.new("invalid decimal")
        return text unless portable && type.upcase == "TEXT"
        Records.decimal_text(text) || raise Invalid.new("invalid decimal")
      end

      # Only prostore's own columns have a known format. In others a time stays
      # as it was typed, because a column may hold dates only.
      private def convert_time(text : String, portable : String?, type : String) : Time | String
        type = type.upcase
        return text if portable.nil? && type.starts_with?("TIME") && !type.starts_with?("TIMESTAMP")
        time = parse_time?(text) || raise Invalid.new("invalid time — expected YYYY-MM-DD HH:MM:SS")
        portable ? time : text
      end

      private def convert_json(text : String, portable : String?) : String
        JSON.parse(text)
        case portable
        when "array_int32"   then Array(Int32?).from_json(text)
        when "array_int64"   then Array(Int64?).from_json(text)
        when "array_float32" then Array(Float32?).from_json(text)
        when "array_float64" then Array(Float64?).from_json(text)
        when "array_string"  then Array(String?).from_json(text)
        when "array_bool"    then Array(Bool?).from_json(text)
        when .try(&.starts_with?("array_"))
          Array(JSON::Any).from_json(text)
        end
        text
      rescue ex : JSON::ParseException
        expected = portable.try(&.lchop?("array_"))
        message = expected ? "expected a JSON list of #{expected}" : "invalid JSON"
        raise Invalid.new("#{message}: #{ex.message.to_s.lines.first?}")
      end

      private def convert_enum(text : String, portable : String?, info : EnumColumn) : ::DB::Any
        if portable == "enum_int"
          number = text.to_i64? || raise Invalid.new("invalid integer")
          known = if info.is_flags
                    number & ~info.members.reduce(0_i64) { |mask, member| mask | member.value } == 0
                  else
                    info.members.any? { |member| member.value == number }
                  end
          raise Invalid.new("#{number} is not a member of the enum") unless known
          number
        else
          raise Invalid.new("#{text} is not a member of the enum") unless info.members.any? { |member| member.wire_name == text }
          text
        end
      end
    end
  end
end
