# frozen_string_literal: true

require_relative "errors"
require_relative "cbor"

module Tremula
  # A Tremula command request: `[op, path?, value?, opts?]` with trailing nulls omitted.
  class Request
    attr_reader :op, :path, :value, :opts

    def initialize(op, path = nil, value = nil, opts = nil)
      @op = op.to_s
      @path = path
      @value = value
      @opts = opts && !opts.empty? ? opts : nil
    end

    def to_a
      if @opts
        [@op, @path, @value, @opts]
      elsif !@value.nil?
        [@op, @path, @value]
      elsif !@path.nil?
        [@op, @path]
      else
        [@op]
      end
    end

    def encode_payload
      CBOR.encode(to_a)
    end

    def with_opts(new_opts)
      self.class.new(@op, @path, @value, new_opts)
    end

    # Takes what `call` does: a request, or the parts of one.
    def self.build(op_or_request, path = nil, value = nil, opts = nil, params: nil)
      return op_or_request if op_or_request.is_a?(Request)

      opts = (opts || {}).merge("params" => params) if params
      new(op_or_request, path, value, opts)
    end

    def self.coerce(item)
      case item
      when Request
        item
      when Array
        raise ArgumentError, "Request array must have 1 to 4 elements" unless item.length.between?(1, 4)

        new(item[0], item[1], item[2], item[3])
      else
        raise ArgumentError, "Expected Tremula::Request or Array, got #{item.class}"
      end
    end
  end

  # Tremula 8-byte big-endian binary wire frame.
  #
  #   Byte 0:   (version << 4) | type
  #   Byte 1:   flags
  #   Bytes 2-3: id (uint16 big-endian)
  #   Bytes 4-7: payload length (uint32 big-endian, max 64 MiB)
  #   Bytes 8..: CBOR payload
  class Frame
    VERSION          = 1
    HEADER_SIZE      = 8
    MAX_PAYLOAD_SIZE = 67_108_864 # 64 MiB
    CONNECTION_ID    = 0

    TYPE_REQUEST  = 1
    TYPE_RESPONSE = 2
    TYPE_ERROR    = 3
    TYPE_PUSH     = 4

    FLAG_NONE          = 0x00
    FLAG_NO_REPLY      = 0x01
    FLAG_FORWARDED     = 0x04
    FLAG_END_OF_STREAM = 0x08

    ALLOWED_FLAGS = {
      TYPE_REQUEST  => FLAG_NO_REPLY | FLAG_FORWARDED,
      TYPE_RESPONSE => FLAG_NONE,
      TYPE_ERROR    => FLAG_NONE,
      TYPE_PUSH     => FLAG_END_OF_STREAM
    }.freeze

    attr_reader :type, :flags, :id, :payload

    def initialize(type:, id:, payload:, flags: FLAG_NONE)
      @type = type
      @flags = flags
      @id = id
      @payload = payload.encoding == Encoding::BINARY ? payload : payload.b
    end

    def request?
      @type == TYPE_REQUEST
    end

    def response?
      @type == TYPE_RESPONSE
    end

    def error?
      @type == TYPE_ERROR
    end

    def push?
      @type == TYPE_PUSH
    end

    def no_reply?
      (@flags & FLAG_NO_REPLY) != 0
    end

    def forwarded?
      (@flags & FLAG_FORWARDED) != 0
    end

    def end_of_stream?
      (@flags & FLAG_END_OF_STREAM) != 0
    end

    def encode
      self.class.encode(@type, @id, @payload, flags: @flags)
    end

    def decode_payload
      CBOR.decode(@payload)
    end

    def decode_error
      val = decode_payload
      if val.is_a?(Hash)
        code = val["code"].is_a?(String) ? val["code"] : "ERR"
        msg = val["message"].is_a?(String) ? val["message"] : "Unknown error"
        ClientError.from_code(code, msg)
      else
        ClientError.new("ERR", val.to_s)
      end
    end

    def self.encode(type, id, payload, flags: FLAG_NONE)
      bin_payload = payload.encoding == Encoding::BINARY ? payload : payload.b
      validate_header!(VERSION, type, flags, id, bin_payload.bytesize)
      header = [(VERSION << 4) | type, flags, id, bin_payload.bytesize].pack("CCnN")
      header << bin_payload
    end

    def self.encode_request(request, id:, flags: FLAG_NONE)
      req = Request.coerce(request)
      encode(TYPE_REQUEST, id, req.encode_payload, flags: flags)
    end

    def self.decode(bytes)
      bin = bytes.encoding == Encoding::BINARY ? bytes : bytes.b
      raise ProtocolError, "Truncated frame header" if bin.bytesize < HEADER_SIZE

      ver_type, flags, id, length = bin.byteslice(0, HEADER_SIZE).unpack("CCnN")
      version = ver_type >> 4
      type = ver_type & 0x0f
      validate_header!(version, type, flags, id, length)

      expected_total = HEADER_SIZE + length
      raise ProtocolError, "Truncated frame payload" if bin.bytesize < expected_total
      raise ProtocolError, "Trailing bytes after frame" if bin.bytesize > expected_total

      payload = bin.byteslice(HEADER_SIZE, length)
      new(type: type, id: id, payload: payload, flags: flags)
    end

    def self.read(io)
      header = read_exact(io, HEADER_SIZE, allow_clean_eof: true)
      return nil if header.nil?

      ver_type, flags, id, length = header.unpack("CCnN")
      version = ver_type >> 4
      type = ver_type & 0x0f
      validate_header!(version, type, flags, id, length)

      payload = length == 0 ? String.new(encoding: Encoding::BINARY) : read_exact(io, length, allow_clean_eof: false)
      new(type: type, id: id, payload: payload, flags: flags)
    end

    def self.validate_header!(version, type, flags, id, length)
      raise ProtocolError, "Unsupported wire version: #{version}" unless version == VERSION

      allowed = ALLOWED_FLAGS[type]
      raise ProtocolError, "Unknown frame type: #{type}" unless allowed
      raise ProtocolError, format("Disallowed flags 0x%02x for frame type %d", flags, type) if (flags & ~allowed) != 0
      raise ProtocolError, "Frame id out of range: #{id}" unless id.between?(0, 0xffff)
      raise ProtocolError, "Payload length #{length} exceeds max #{MAX_PAYLOAD_SIZE}" if length > MAX_PAYLOAD_SIZE

      case type
      when TYPE_REQUEST
        if (flags & FLAG_NO_REPLY) != 0
          raise ProtocolError, "NO_REPLY request must use id 0" unless id == CONNECTION_ID
        elsif id == CONNECTION_ID
          raise ProtocolError, "Request without NO_REPLY cannot use id 0"
        end
      when TYPE_RESPONSE, TYPE_PUSH
        raise ProtocolError, "Frame type #{type} cannot use id 0" if id == CONNECTION_ID
      end
    end

    def self.read_exact(io, size, allow_clean_eof:)
      buf = String.new(capacity: size, encoding: Encoding::BINARY)
      remaining = size
      while remaining > 0
        chunk = io.read(remaining)
        if chunk.nil? || chunk.empty?
          return nil if allow_clean_eof && buf.empty?

          raise EOFError, "Unexpected EOF while reading frame"
        end
        buf << chunk
        remaining -= chunk.bytesize
      end
      buf
    end
    private_class_method :read_exact
  end
end
