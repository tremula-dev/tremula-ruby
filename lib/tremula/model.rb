# frozen_string_literal: true

require "set"
require_relative "errors"
require_relative "mapper"

module Tremula
  # Declarative Ruby object mapping mixin for Tremula documents.
  #
  # Example:
  #   class CartItem
  #     include Tremula::Model
  #     attribute :sku, String
  #     attribute :qty, Integer, default: 1
  #   end
  #
  #   class Session
  #     include Tremula::Model
  #     attribute :user_name, String, as: "name"
  #     attribute :views, Integer, default: 0
  #     attribute :active, :boolean, default: true
  #     attribute :tags, Set, of: String
  #     attribute :cart, Array, of: CartItem
  #     attribute :created_at, Time, optional: true
  #   end
  module Model
    NO_DEFAULT = Object.new.freeze

    # Metadata for a declared model attribute.
    class Attribute
      attr_reader :name, :ivar, :type, :key, :key_sym, :of, :default

      def initialize(name:, type: nil, as: nil, default: NO_DEFAULT, of: nil, optional: false)
        @name = name.to_sym
        @ivar = :"@#{@name}"
        @type = type
        @key = (as || @name).to_s.freeze
        @key_sym = @key.to_sym
        @has_default = !default.equal?(NO_DEFAULT)
        @default = @has_default ? default : nil
        @of = of
        @optional = !!optional || (@has_default && @default.nil?)
      end

      def has_default?
        @has_default
      end

      def optional?
        @optional
      end

      def boolean?
        @type == :boolean || @type == :bool
      end

      def implicit_collection_default?
        !@has_default && !@optional && (@type == Array || @type == Set || @type == Hash)
      end

      def required?
        !@has_default && !@optional && !implicit_collection_default?
      end

      def default_value
        if @has_default
          val = @default.respond_to?(:call) ? @default.call : @default
          dup_if_mutable(val)
        elsif @optional
          nil
        elsif @type == Array
          []
        elsif @type == Set
          Set.new
        elsif @type == Hash
          {}
        end
      end

      private

      def dup_if_mutable(val)
        case val
        when Array
          val.map { |el| dup_if_mutable(el) }
        when Set
          Set.new(val.map { |el| dup_if_mutable(el) })
        when Hash
          val.transform_values { |v| dup_if_mutable(v) }
        when String
          val.frozen? ? val : val.dup
        else
          val
        end
      end
    end

    def self.included(base)
      base.extend(ClassMethods)
      base.instance_variable_set(:@tremula_attributes, {})
    end

    # Class-level declarative DSL and deserialization entrypoint.
    module ClassMethods
      def inherited(subclass)
        super
        subclass.instance_variable_set(:@tremula_attributes, tremula_attributes.dup)
      end

      def tremula_attributes
        defined?(@tremula_attributes) ? @tremula_attributes : (@tremula_attributes = {})
      end

      # Declares a mapped attribute with reader/writer accessors.
      def attribute(name, type = nil, as: nil, default: NO_DEFAULT, of: nil, optional: false)
        attr = Attribute.new(
          name: name,
          type: type,
          as: as,
          default: default,
          of: of,
          optional: optional
        )
        tremula_attributes[attr.name] = attr
        attr_accessor attr.name

        if attr.boolean?
          ivar = attr.ivar
          define_method(:"#{attr.name}?") { !!instance_variable_get(ivar) }
        end

        attr
      end

      # Reconstructs a model instance from a Tremula wire Hash (string or symbol keys).
      def from_tremula_value(value)
        return nil if value.nil?
        return value if value.is_a?(self)

        unless value.is_a?(Hash)
          raise MappingError, "Expected Hash for #{name || inspect}, got #{value.class}"
        end

        kwargs = {}
        tremula_attributes.each_value do |attr|
          present, raw = fetch_wire_value(value, attr)
          if !present
            if attr.required?
              raise MappingError, "Missing required attribute :#{attr.name} (key #{attr.key.inspect}) for #{name || inspect}"
            end

            next
          end

          if raw.nil?
            unless attr.optional?
              raise MappingError, "Attribute :#{attr.name} cannot be nil for #{name || inspect}"
            end

            kwargs[attr.name] = nil
          else
            kwargs[attr.name] = Mapper.from_value(raw, attr.type, of: attr.of)
          end
        end

        new(**kwargs)
      end

      private

      def fetch_wire_value(hash, attr)
        if hash.key?(attr.key)
          [true, hash[attr.key]]
        elsif hash.key?(attr.key_sym)
          [true, hash[attr.key_sym]]
        else
          [false, nil]
        end
      end
    end

    def initialize(**kwargs)
      attrs = self.class.tremula_attributes

      unless kwargs.empty?
        unknown = kwargs.keys.reject { |k| attrs.key?(k) }
        unless unknown.empty?
          label = unknown.length == 1 ? "unknown keyword" : "unknown keywords"
          raise ArgumentError, "#{label}: #{unknown.map(&:inspect).join(', ')}"
        end
      end

      attrs.each_value do |attr|
        val =
          if kwargs.key?(attr.name)
            raw = kwargs[attr.name]
            if raw.nil?
              unless attr.optional?
                raise MappingError, "Attribute :#{attr.name} cannot be nil for #{self.class.name || self.class.inspect}"
              end

              nil
            else
              Mapper.from_value(raw, attr.type, of: attr.of)
            end
          elsif attr.required?
            raise ArgumentError, "missing keyword: :#{attr.name}"
          else
            attr.default_value
          end

        instance_variable_set(attr.ivar, val)
      end
    end

    # Returns a Ruby symbol-keyed Hash of all declared attributes.
    def to_h
      out = {}
      self.class.tremula_attributes.each_value do |attr|
        out[attr.name] = instance_variable_get(attr.ivar)
      end
      out
    end

    # Returns a CBOR-ready string-keyed Hash respecting `as:` wire renames
    # and recursively mapping nested models, `Data`, `Struct`, and collections.
    def to_tremula_value
      out = {}
      self.class.tremula_attributes.each_value do |attr|
        val = instance_variable_get(attr.ivar)
        next if val.nil? && attr.optional?

        out[attr.key] = Mapper.to_value(val)
      end
      out
    end

    def ==(other)
      return false unless other.instance_of?(self.class)

      self.class.tremula_attributes.each_value.all? do |attr|
        instance_variable_get(attr.ivar) == other.instance_variable_get(attr.ivar)
      end
    end

    def eql?(other)
      return false unless other.instance_of?(self.class)

      self.class.tremula_attributes.each_value.all? do |attr|
        instance_variable_get(attr.ivar).eql?(other.instance_variable_get(attr.ivar))
      end
    end

    def hash
      values = self.class.tremula_attributes.each_value.map { |attr| instance_variable_get(attr.ivar) }
      [self.class, values].hash
    end

    def inspect
      fields = self.class.tremula_attributes.each_value.map do |attr|
        "#{attr.name}=#{instance_variable_get(attr.ivar).inspect}"
      end
      "#<#{self.class.name || self.class.inspect} #{fields.join(' ')}>"
    end
  end
end
