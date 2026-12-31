# frozen_string_literal: true

require "set"
require "time"
require_relative "errors"
require_relative "cbor"

module Tremula
  # Bidirectional object mapper between Ruby objects (`Tremula::Model`,
  # `Data.define`, `Struct`, collections, and primitives) and Tremula CBOR
  # wire values.
  module Mapper
    module_function

    # Converts a Ruby object into a CBOR-encodable Tremula value.
    #
    # - `Tremula::Model` (and any object responding to `#to_tremula_value`)
    #   delegates to `#to_tremula_value`.
    # - `Data` (Ruby 3.2+) and `Struct` instances are converted to string-keyed
    #   `Hash`es with recursively mapped values.
    # - `Array`, `Set`, and `Hash` are mapped recursively (symbol hash keys
    #   become strings).
    # - Primitives (`nil`, booleans, `Integer`, `Float`, `String`,
    #   `Tremula::Bytes`, `Time`) pass through unchanged.
    def to_value(obj)
      case obj
      when nil, true, false, Integer, Float, String, Bytes, Time
        obj
      when Array
        obj.map { |item| to_value(item) }
      when Set
        Set.new(obj.map { |item| to_value(item) })
      when Hash
        obj.each_with_object({}) do |(k, v), out|
          key = k.is_a?(Symbol) ? k.name : k
          out[key] = to_value(v)
        end
      else
        if obj.respond_to?(:to_tremula_value)
          obj.to_tremula_value
        elsif data_instance?(obj) || struct_instance?(obj)
          obj.to_h.each_with_object({}) do |(k, v), out|
            out[k.to_s] = to_value(v)
          end
        else
          obj
        end
      end
    end

    # Converts a Tremula value into an instance of `target_class`.
    #
    # Supports:
    # - `Tremula::Model` subclasses (or any class responding to `.from_tremula_value`)
    # - Ruby 3.2+ `Data.define(...)` classes
    # - `Struct.new(...)` classes (both positional and `keyword_init: true`)
    # - Typed collection shorthands like `[CartItem]` or `(Array, of: CartItem)`
    # - Built-in scalar and collection types (`String`, `Symbol`, `Integer`,
    #   `Float`, `:boolean`, `Time`, `Tremula::Bytes`, `Array`, `Set`, `Hash`)
    def from_value(value, target_class, of: nil)
      return nil if value.nil?
      return value if target_class.nil? || target_class == Object

      # Shorthand `as: [CartItem]` for mapping an array of models
      if target_class.is_a?(Array) && target_class.length == 1
        return from_array_value(value, target_class.first)
      end

      if target_class.respond_to?(:from_tremula_value)
        return value if target_class.is_a?(Class) && value.is_a?(target_class)

        return target_class.from_tremula_value(value)
      end

      if data_class?(target_class)
        return from_data_value(value, target_class)
      end

      if struct_class?(target_class)
        return from_struct_value(value, target_class)
      end

      from_primitive_value(value, target_class, of: of)
    end

    def data_instance?(obj)
      defined?(::Data) && obj.is_a?(::Data)
    end

    def data_class?(klass)
      defined?(::Data) && klass.is_a?(Class) && klass < ::Data
    end

    def struct_instance?(obj)
      obj.is_a?(::Struct)
    end

    def struct_class?(klass)
      klass.is_a?(Class) && klass < ::Struct
    end

    def from_data_value(value, target_class)
      return value if value.is_a?(target_class)
      raise MappingError, "Expected Hash for #{target_class}, got #{value.class}" unless value.is_a?(Hash)

      kwargs = {}
      target_class.members.each do |member|
        str_key = member.name
        if value.key?(str_key)
          kwargs[member] = value[str_key]
        elsif value.key?(member)
          kwargs[member] = value[member]
        end
      end
      target_class.new(**kwargs)
    rescue ArgumentError => e
      raise MappingError, "Failed to map #{target_class}: #{e.message}"
    end

    def from_struct_value(value, target_class)
      return value if value.is_a?(target_class)
      raise MappingError, "Expected Hash for #{target_class}, got #{value.class}" unless value.is_a?(Hash)

      if target_class.keyword_init?
        kwargs = {}
        target_class.members.each do |member|
          str_key = member.name
          if value.key?(str_key)
            kwargs[member] = value[str_key]
          elsif value.key?(member)
            kwargs[member] = value[member]
          end
        end
        target_class.new(**kwargs)
      else
        args = target_class.members.map do |member|
          str_key = member.name
          if value.key?(str_key)
            value[str_key]
          elsif value.key?(member)
            value[member]
          end
        end
        target_class.new(*args)
      end
    rescue ArgumentError => e
      raise MappingError, "Failed to map #{target_class}: #{e.message}"
    end

    def from_array_value(value, element_type)
      unless value.is_a?(Array) || value.is_a?(Set)
        raise MappingError, "Expected Array, got #{value.class}"
      end

      arr = value.is_a?(Array) ? value : value.to_a
      element_type ? arr.map { |el| from_value(el, element_type) } : arr.dup
    end

    def from_set_value(value, element_type)
      unless value.is_a?(Set) || value.is_a?(Array)
        raise MappingError, "Expected Set or Array, got #{value.class}"
      end

      if element_type
        Set.new(value.map { |el| from_value(el, element_type) })
      else
        value.is_a?(Set) ? value.dup : Set.new(value)
      end
    end

    def from_hash_value(value, value_type)
      raise MappingError, "Expected Hash, got #{value.class}" unless value.is_a?(Hash)

      value_type ? value.transform_values { |v| from_value(v, value_type) } : value.dup
    end

    def from_primitive_value(value, target_class, of: nil)
      case target_class
      when :boolean, :bool
        return value if value == true || value == false

        raise MappingError, "Expected boolean, got #{value.class}"
      when ->(t) { t == String }
        if value.is_a?(String)
          raise MappingError, "Expected text String, got binary String (use Tremula::Bytes)" if value.encoding == Encoding::BINARY

          value
        elsif value.is_a?(Symbol)
          value.name
        else
          raise MappingError, "Expected String, got #{value.class}"
        end
      when ->(t) { t == Symbol }
        if value.is_a?(Symbol)
          value
        elsif value.is_a?(String)
          value.to_sym
        else
          raise MappingError, "Expected Symbol or String, got #{value.class}"
        end
      when ->(t) { t == Integer }
        return value if value.is_a?(Integer)

        raise MappingError, "Expected Integer, got #{value.class}"
      when ->(t) { t == Float }
        return value if value.is_a?(Float)
        return value.to_f if value.is_a?(Integer)

        raise MappingError, "Expected Float, got #{value.class}"
      when ->(t) { t == Time }
        from_time_value(value)
      when ->(t) { t == Bytes }
        return value if value.is_a?(Bytes)
        return Bytes.new(value) if value.is_a?(String)

        raise MappingError, "Expected Tremula::Bytes or String, got #{value.class}"
      when ->(t) { t == Array }
        from_array_value(value, of)
      when ->(t) { t == Set }
        from_set_value(value, of)
      when ->(t) { t == Hash }
        from_hash_value(value, of)
      else
        return value if target_class.is_a?(Module) && value.is_a?(target_class)

        raise MappingError, "Unsupported target type: #{target_class.inspect}"
      end
    end

    def from_time_value(value)
      case value
      when Time
        value
      when String
        begin
          Time.iso8601(value).utc
        rescue ArgumentError
          raise MappingError, "Invalid ISO 8601 Time string: #{value.inspect}"
        end
      when Integer, Float
        Time.at(value).utc
      else
        raise MappingError, "Expected Time, got #{value.class}"
      end
    end
  end
end
