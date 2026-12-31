# frozen_string_literal: true

module Tremula
  # Base error class for all Tremula client errors.
  class Error < StandardError
  end

  # Error returned by a Tremula server in an Error frame.
  class ClientError < Error
    attr_reader :code, :detail

    def initialize(code, detail)
      @code = code.to_s
      @detail = detail.to_s
      super("#{@code} #{@detail}")
    end

    def self.from_code(code, detail)
      case code
      when "WRONGTYPE"
        WrongTypeError.new(detail)
      when "INVALIDPATH"
        InvalidPathError.new(detail)
      when "OOM"
        OutOfMemoryError.new(detail)
      else
        new(code, detail)
      end
    end
  end

  # Raised when an operation targets a value of the wrong type (`WRONGTYPE`).
  class WrongTypeError < ClientError
    def initialize(detail)
      super("WRONGTYPE", detail)
    end
  end

  # Raised when a path is malformed or disallowed (`INVALIDPATH`).
  class InvalidPathError < ClientError
    def initialize(detail)
      super("INVALIDPATH", detail)
    end
  end

  # Raised when the server reaches its memory limit (`OOM`).
  class OutOfMemoryError < ClientError
    def initialize(detail = "OOM command not allowed when used memory > 'maxmemory'")
      super("OOM", detail)
    end
  end

  # Raised on malformed wire frames, invalid CBOR payloads, or protocol violations.
  class ProtocolError < Error
  end

  # Raised when a request could not be sent because the connection is already closed,
  # guaranteeing it had no side effects on the server.
  class NotSentError < Error
  end

  # Raised when object mapping between Ruby types and Tremula values fails.
  class MappingError < Error
  end
end
