# frozen_string_literal: true

require_relative "errors"

module Tremula
  # Slot routing using 64-bit FNV-1a hashing and configurable namespace shard depths.
  class ShardRouter
    DEFAULT_SLOTS    = 256
    FNV_OFFSET_BASIS = 14_695_981_039_346_656_037 # 0xcbf29ce484222325
    FNV_PRIME        = 1_099_511_628_211          # 0x100000001b3
    MASK_64          = 0xffffffffffffffff

    RouteResult = Data.define(:slot, :owner_key) do
      def single_shard?
        !slot.nil?
      end

      def self.scatter
        @scatter ||= new(slot: nil, owner_key: nil)
      end
    end

    attr_reader :slot_count, :default_depth

    def initialize(slot_count: DEFAULT_SLOTS, default_depth: 1, rules: {})
      raise ArgumentError, "slot_count must be >= 1" if slot_count < 1
      raise ArgumentError, "default_depth must be >= 1" if default_depth < 1

      @slot_count = slot_count
      @default_depth = default_depth
      @rules = {}
      @sorted_rules = []
      rules.each { |prefix, depth| set_depth(prefix, depth) }
    end

    def set_depth(prefix, depth)
      raise ClientError.new("ERR", "Shard depth must be >= 1") if depth < 1

      keys = parse_rule_prefix(prefix)
      if depth < keys.length
        raise ClientError.new("ERR", "Shard depth (#{depth}) cannot be smaller than prefix length (#{keys.length})")
      end

      @rules[keys] = depth
      rebuild_sorted_rules!
    end

    def remove_depth(prefix)
      keys = parse_rule_prefix(prefix)
      removed = !@rules.delete(keys).nil?
      rebuild_sorted_rules! if removed
      removed
    end

    def rules
      @rules.each_with_object({}) { |(keys, depth), out| out[keys.join(".")] = depth }
    end

    def route(path)
      return RouteResult.scatter if path.nil? || path.empty? || path == "."

      leading = extract_leading_keys(path)
      return RouteResult.scatter if leading.empty?

      target_depth = depth_for(leading)
      return RouteResult.scatter if leading.length < target_depth

      owner_keys = leading.first(target_depth)
      slot = hash_keys(owner_keys) % @slot_count
      owner_key = target_depth == 1 ? owner_keys[0] : owner_keys.join(".")
      RouteResult.new(slot: slot, owner_key: owner_key)
    end

    def slot_for(path)
      route(path).slot
    end

    private

    def parse_rule_prefix(prefix)
      keys = prefix.to_s.split(".", -1)
      if keys.empty? || keys.any? { |k| !simple_key?(k) }
        raise InvalidPathError, "Shard rule prefix must consist of simple key segments: #{prefix.inspect}"
      end

      keys
    end

    def simple_key?(segment)
      !segment.empty? && segment.match?(/\A[A-Za-z0-9_-]+\z/)
    end

    def extract_leading_keys(path)
      keys = []
      i = 0
      len = path.bytesize

      while i < len
        j = i
        while j < len && simple_key_byte?(path.getbyte(j))
          j += 1
        end
        break if j == i

        if j == len
          keys << path.byteslice(i, j - i)
          break
        end

        sep = path.getbyte(j)
        if sep == 46 # '.'
          keys << path.byteslice(i, j - i)
          break if j + 1 < len && path.getbyte(j + 1) == 46 # '..' recursive descent

          i = j + 1
        elsif sep == 91 # '['
          keys << path.byteslice(i, j - i)
          break
        else
          break
        end
      end

      keys
    end

    def simple_key_byte?(b)
      (b >= 48 && b <= 57) ||  # 0-9
        (b >= 65 && b <= 90) || # A-Z
        (b >= 97 && b <= 122) || # a-z
        b == 95 || b == 45 # '_' or '-'
    end

    def depth_for(leading_keys)
      @sorted_rules.each do |prefix_keys, depth|
        next if prefix_keys.length > leading_keys.length

        matched = true
        prefix_keys.each_with_index do |pk, idx|
          if leading_keys[idx] != pk
            matched = false
            break
          end
        end
        return depth if matched
      end
      @default_depth
    end

    def hash_keys(keys)
      hash = FNV_OFFSET_BASIS
      keys.each_with_index do |key, idx|
        if idx > 0
          hash = ((hash ^ 0) * FNV_PRIME) & MASK_64
        end
        key.each_byte do |byte|
          hash = ((hash ^ byte) * FNV_PRIME) & MASK_64
        end
      end
      hash
    end

    def rebuild_sorted_rules!
      @sorted_rules = @rules.to_a.sort_by { |keys, _| -keys.length }
    end
  end
end
