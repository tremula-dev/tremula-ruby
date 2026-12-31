# frozen_string_literal: true

require "set"
require "time"
require_relative "errors"

module Tremula
  # Explicit wrapper for raw binary data (CBOR major type 2).
  #
  # Both `Tremula::Bytes` and `String` instances with `Encoding::BINARY` encode
  # as CBOR byte strings. Decoded CBOR byte strings are returned as
  # `Encoding::BINARY` `String`s for direct interoperability with Ruby I/O and
  # prepared path handles (`"PH"`).
  class Bytes
    attr_reader :data

    def initialize(data)
      @data = String.new(data.to_str, encoding: Encoding::BINARY).freeze
    end

    def to_s
      @data
    end

    alias to_str to_s

    def bytesize
      @data.bytesize
    end

    def bytes
      @data.bytes
    end

    def ==(other)
      case other
      when Bytes
        @data == other.data
      when String
        other.encoding == Encoding::BINARY && @data == other
      else
        false
      end
    end

    alias eql? ==

    def hash
      @data.hash
    end

    def inspect
      "#<Tremula::Bytes #{@data.bytesize} bytes>"
    end
  end

  # Self-contained restricted RFC 8949 CBOR encoder/decoder matching the Tremula
  # wire protocol profile.
  module CBOR
    MAJOR_UINT   = 0
    MAJOR_NEGINT = 1
    MAJOR_BYTES  = 2
    MAJOR_TEXT   = 3
    MAJOR_ARRAY  = 4
    MAJOR_MAP    = 5
    MAJOR_TAG    = 6
    MAJOR_SIMPLE = 7

    SIMPLE_FALSE     = 0xf4
    SIMPLE_TRUE      = 0xf5
    SIMPLE_NULL      = 0xf6
    SIMPLE_UNDEFINED = 0xf7
    SIMPLE_F16       = 0xf9
    SIMPLE_F32       = 0xfa
    SIMPLE_F64       = 0xfb

    TAG_DATETIME = 0
    TAG_EPOCH    = 1
    TAG_SET      = 258

    INT64_MAX = (1 << 63) - 1
    INT64_MIN = -(1 << 63)
    MAX_DEPTH = 1024

    module_function

    def encode(value)
      buf = String.new(capacity: 64, encoding: Encoding::BINARY)
      encode_into(value, buf)
      buf
    end

    def encode_into(value, buf)
      case value
      when nil
        buf << SIMPLE_NULL
      when false
        buf << SIMPLE_FALSE
      when true
        buf << SIMPLE_TRUE
      when Integer
        if value >= 0
          raise ProtocolError, "Integer out of signed 64-bit range: #{value}" if value > INT64_MAX

          write_head(buf, MAJOR_UINT, value)
        else
          raise ProtocolError, "Integer out of signed 64-bit range: #{value}" if value < INT64_MIN

          write_head(buf, MAJOR_NEGINT, -1 - value)
        end
      when Float
        buf << SIMPLE_F64
        buf << [value].pack("G")
      when Bytes
        raw = value.data
        write_head(buf, MAJOR_BYTES, raw.bytesize)
        buf << raw
      when String
        if value.encoding == Encoding::BINARY
          write_head(buf, MAJOR_BYTES, value.bytesize)
          buf << value
        else
          utf8 = value.encoding == Encoding::UTF_8 ? value : value.encode(Encoding::UTF_8)
          raise ProtocolError, "Invalid UTF-8 string" unless utf8.valid_encoding?

          write_head(buf, MAJOR_TEXT, utf8.bytesize)
          buf << utf8.b
        end
      when Array
        write_head(buf, MAJOR_ARRAY, value.length)
        value.each { |item| encode_into(item, buf) }
      when Hash
        write_head(buf, MAJOR_MAP, value.length)
        value.each do |k, v|
          key =
            case k
            when String
              raise ProtocolError, "CBOR map keys must be text, not binary" if k.encoding == Encoding::BINARY

              k.encoding == Encoding::UTF_8 ? k : k.encode(Encoding::UTF_8)
            when Symbol
              k.name
            else
              raise ProtocolError, "CBOR map keys must be strings, got #{k.class}"
            end
          raise ProtocolError, "Invalid UTF-8 map key" unless key.valid_encoding?

          write_head(buf, MAJOR_TEXT, key.bytesize)
          buf << key.b
          encode_into(v, buf)
        end
      when Set
        write_head(buf, MAJOR_TAG, TAG_SET)
        write_head(buf, MAJOR_ARRAY, value.length)
        value.each { |item| encode_into(item, buf) }
      when Time
        write_head(buf, MAJOR_TAG, TAG_DATETIME)
        ts = value.utc.iso8601(9)
        write_head(buf, MAJOR_TEXT, ts.bytesize)
        buf << ts.b
      else
        raise ProtocolError, "Unsupported CBOR value type: #{value.class}"
      end
    end

    def write_head(buf, major, n)
      prefix = major << 5
      if n < 24
        buf << (prefix | n)
      elsif n <= 0xff
        buf << (prefix | 24)
        buf << n
      elsif n <= 0xffff
        buf << (prefix | 25)
        buf << [n].pack("n")
      elsif n <= 0xffffffff
        buf << (prefix | 26)
        buf << [n].pack("N")
      else
        buf << (prefix | 27)
        buf << [n].pack("Q>")
      end
    end

    def decode(bytes, max_depth: MAX_DEPTH)
      decoder = Decoder.new(bytes)
      value = decoder.read_value(max_depth)
      raise ProtocolError, "Trailing bytes after CBOR payload" unless decoder.eof?

      value
    end

    # Stateful single-pass binary CBOR decoder.
    class Decoder
      def initialize(bytes)
        @bytes = bytes.encoding == Encoding::BINARY ? bytes : bytes.b
        @pos = 0
        @len = @bytes.bytesize
      end

      def eof?
        @pos == @len
      end

      def read_value(depth)
        initial = read_byte
        major = initial >> 5
        ai = initial & 0x1f

        case major
        when MAJOR_UINT
          val = read_arg(ai)
          raise ProtocolError, "Unsigned integer exceeds signed 64-bit range" if val > INT64_MAX

          val
        when MAJOR_NEGINT
          val = read_arg(ai)
          raise ProtocolError, "Negative integer exceeds signed 64-bit range" if val > INT64_MAX

          -1 - val
        when MAJOR_BYTES
          length = read_length(ai)
          read_slice(length)
        when MAJOR_TEXT
          length = read_length(ai)
          str = read_slice(length).force_encoding(Encoding::UTF_8)
          raise ProtocolError, "Invalid UTF-8 in CBOR text string" unless str.valid_encoding?

          str
        when MAJOR_ARRAY
          raise ProtocolError, "CBOR payload is nested too deeply" if depth <= 0

          count = read_length(ai)
          raise ProtocolError, "Truncated CBOR array" if count > remaining

          Array.new(count) { read_value(depth - 1) }
        when MAJOR_MAP
          raise ProtocolError, "CBOR payload is nested too deeply" if depth <= 0

          count = read_length(ai)
          raise ProtocolError, "Truncated CBOR map" if count * 2 > remaining

          map = {}
          count.times do
            key = read_text_key
            raise ProtocolError, "CBOR map has duplicate key: #{key.inspect}" if map.key?(key)

            map[key] = read_value(depth - 1)
          end
          map
        when MAJOR_TAG
          tag = read_arg(ai)
          read_tagged(tag, depth)
        when MAJOR_SIMPLE
          read_simple(initial)
        else
          raise ProtocolError, "Unknown CBOR major type: #{major}"
        end
      end

      private

      def remaining
        @len - @pos
      end

      def read_byte
        raise ProtocolError, "Truncated CBOR payload" if @pos >= @len

        b = @bytes.getbyte(@pos)
        @pos += 1
        b
      end

      def read_slice(n)
        raise ProtocolError, "Truncated CBOR payload" if n > remaining

        slice = @bytes.byteslice(@pos, n)
        @pos += n
        slice
      end

      def read_arg(ai)
        if ai < 24
          ai
        elsif ai == 24
          read_byte
        elsif ai == 25
          read_slice(2).unpack1("n")
        elsif ai == 26
          read_slice(4).unpack1("N")
        elsif ai == 27
          read_slice(8).unpack1("Q>")
        elsif ai == 31
          raise ProtocolError, "Indefinite-length CBOR items are not allowed"
        else
          raise ProtocolError, "Invalid CBOR additional info: #{ai}"
        end
      end

      def read_length(ai)
        len = read_arg(ai)
        raise ProtocolError, "CBOR length exceeds remaining payload" if len > remaining

        len
      end

      def read_text_key
        initial = read_byte
        raise ProtocolError, "CBOR map keys must be text strings" unless (initial >> 5) == MAJOR_TEXT

        length = read_length(initial & 0x1f)
        str = read_slice(length).force_encoding(Encoding::UTF_8)
        raise ProtocolError, "Invalid UTF-8 in CBOR map key" unless str.valid_encoding?

        str
      end

      def read_tagged(tag, depth)
        raise ProtocolError, "CBOR payload is nested too deeply" if depth <= 0

        case tag
        when TAG_DATETIME
          initial = read_byte
          raise ProtocolError, "CBOR datetime tag requires text string" unless (initial >> 5) == MAJOR_TEXT

          length = read_length(initial & 0x1f)
          str = read_slice(length).force_encoding(Encoding::UTF_8)
          raise ProtocolError, "Invalid UTF-8 in CBOR datetime" unless str.valid_encoding?

          begin
            Time.iso8601(str).utc
          rescue ArgumentError
            raise ProtocolError, "Invalid RFC 3339 datetime: #{str.inspect}"
          end
        when TAG_EPOCH
          epoch = read_value(depth - 1)
          case epoch
          when Integer
            Time.at(epoch).utc
          when Float
            raise ProtocolError, "Non-finite CBOR epoch time" unless epoch.finite?

            Time.at(epoch).utc
          else
            raise ProtocolError, "CBOR epoch tag requires an integer or float"
          end
        when TAG_SET
          arr = read_value(depth - 1)
          raise ProtocolError, "CBOR set tag requires an array" unless arr.is_a?(Array)

          Set.new(arr)
        else
          raise ProtocolError, "Unsupported CBOR tag: #{tag}"
        end
      end

      def read_simple(initial)
        case initial
        when SIMPLE_FALSE
          false
        when SIMPLE_TRUE
          true
        when SIMPLE_NULL, SIMPLE_UNDEFINED
          nil
        when SIMPLE_F16
          decode_float16(read_slice(2).unpack1("n"))
        when SIMPLE_F32
          read_slice(4).unpack1("g")
        when SIMPLE_F64
          read_slice(8).unpack1("G")
        else
          raise ProtocolError, format("Unsupported CBOR simple value: 0x%02x", initial)
        end
      end

      def decode_float16(half)
        sign = (half & 0x8000) != 0 ? -1.0 : 1.0
        exp = (half >> 10) & 0x1f
        mant = half & 0x03ff

        if exp == 0
          sign * (mant * (2.0**-24))
        elsif exp == 31
          mant == 0 ? sign * Float::INFINITY : Float::NAN
        else
          sign * ((1024 + mant) * (2.0**(exp - 25)))
        end
      end
    end
  end
end
