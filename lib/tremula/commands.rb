# frozen_string_literal: true

require_relative "frame"
require_relative "mapper"

module Tremula
  # Full Tremula command convenience API shared by `Client` and `ClusterClient`.
  module Commands
    # --- Connection & Server Admin ---

    def ping(msg = nil)
      call("ping", nil, msg)
    end

    def hello(token: nil)
      call("hello", nil, nil, token ? { "token" => token } : nil)
    end

    def auth(token)
      call("auth", nil, token)
    end

    def info
      call("info")
    end

    def metrics
      call("metrics")
    end

    def dbsize
      call("dbsize")
    end

    def flush(consistency: nil)
      call("flush", nil, nil, build_opts(consistency: consistency))
    end

    def save(all: false)
      call("save", nil, nil, all ? { "all" => true } : nil)
    end

    def memory_usage(path)
      call("memory.usage", path)
    end

    def memory_stats
      call("memory.stats")
    end

    def memory_top(limit: 10)
      call("memory.top", nil, nil, { "limit" => limit })
    end

    def shard_set_depth(prefix, depth)
      call("shard.set_depth", prefix, depth)
    end

    def shard_del_depth(prefix)
      call("shard.del_depth", prefix)
    end

    def shard_rules
      call("shard.rules")
    end

    def shard_route(path)
      call("shard.route", path)
    end

    def shard_stats
      call("shard.stats")
    end

    def cluster_topology
      call("cluster.topology")
    end

    def cluster_drain(node = nil)
      call("cluster.drain", nil, node)
    end

    def cluster_upgrade
      call("cluster.upgrade")
    end

    # --- Tree Operations ---

    def get(path, params: nil, consistency: nil, as: nil)
      value = call("get", path, nil, build_opts(consistency: consistency), params: params)
      return value if as.nil? || value.nil?

      Mapper.from_value(value, as)
    end

    def get_as(path, model_class, params: nil, consistency: nil)
      get(path, params: params, consistency: consistency, as: model_class)
    end

    # Like `get_as`, but raises `Error` if the path does not exist.
    def get!(path, as:, params: nil, consistency: nil)
      value = get(path, params: params, consistency: consistency, as: as)
      raise Error, "Path not found: #{path.inspect}" if value.nil?

      value
    end

    def get_meta(path, params: nil, consistency: nil)
      call("get_meta", path, nil, build_opts(consistency: consistency), params: params)
    end

    def set(
      path,
      value,
      ttl_ms: nil,
      ttl_s: nil,
      idle_ttl_ms: nil,
      expires_at: nil,
      nx: false,
      xx: false,
      keep_ttl: false,
      if_version: nil,
      consistency: nil,
      params: nil
    )
      opts = build_opts(
        ttl_ms: ttl_ms,
        ttl_s: ttl_s,
        idle_ttl_ms: idle_ttl_ms,
        expires_at: expires_at,
        nx: nx,
        xx: xx,
        keep_ttl: keep_ttl,
        if_version: if_version,
        consistency: consistency
      )
      call("set", path, Mapper.to_value(value), opts, params: params)
    end

    def merge(path, value, ttl_ms: nil, ttl_s: nil, expires_at: nil, consistency: nil, params: nil)
      opts = build_opts(ttl_ms: ttl_ms, ttl_s: ttl_s, expires_at: expires_at, consistency: consistency)
      call("merge", path, Mapper.to_value(value), opts, params: params)
    end

    def del(path, consistency: nil, params: nil)
      call("del", path, nil, build_opts(consistency: consistency), params: params)
    end

    def exists?(path, consistency: nil, params: nil)
      call("exists", path, nil, build_opts(consistency: consistency), params: params)
    end

    alias exists exists?

    def type(path, consistency: nil, params: nil)
      call("type", path, nil, build_opts(consistency: consistency), params: params)
    end

    def children(path = ".", consistency: nil)
      call("children", path, nil, build_opts(consistency: consistency))
    end

    def incr(path, delta = 1, consistency: nil, params: nil)
      call("incr", path, delta == 1 ? nil : delta, build_opts(consistency: consistency), params: params)
    end

    def decr(path, delta = 1, consistency: nil, params: nil)
      call("decr", path, delta == 1 ? nil : delta, build_opts(consistency: consistency), params: params)
    end

    def incr_float(path, delta, consistency: nil, params: nil)
      call("incr_float", path, delta.to_f, build_opts(consistency: consistency), params: params)
    end

    def toggle(path, consistency: nil, params: nil)
      call("toggle", path, nil, build_opts(consistency: consistency), params: params)
    end

    def expire(path, ttl_ms: nil, ttl_s: nil, idle_ttl_ms: nil, expires_at: nil, consistency: nil)
      opts = build_opts(
        ttl_ms: ttl_ms,
        ttl_s: ttl_s,
        idle_ttl_ms: idle_ttl_ms,
        expires_at: expires_at,
        consistency: consistency
      )
      call("expire", path, nil, opts)
    end

    def persist(path, consistency: nil)
      call("persist", path, nil, build_opts(consistency: consistency))
    end

    def touch(path, consistency: nil)
      call("touch", path, nil, build_opts(consistency: consistency))
    end

    def pttl(path, consistency: nil)
      call("pttl", path, nil, build_opts(consistency: consistency))
    end

    def ttl(path, consistency: nil)
      ms = pttl(path, consistency: consistency)
      ms < 0 ? ms : (ms + 500) / 1000
    end

    def batch(ops, guards: nil, path: nil, consistency: nil)
      opts = build_opts(consistency: consistency)
      if guards && !guards.empty?
        opts ||= {}
        opts["guards"] = guards
      end
      encoded_ops = ops.map { |op| Request.coerce(op).to_a }
      call("batch", path, encoded_ops, opts)
    end

    # --- Leases ---

    def lease_acquire(path, ttl_ms, owner, consistency: nil)
      opts = build_opts(consistency: consistency) || {}
      opts["ttl_ms"] = ttl_ms
      call("lease.acquire", path, owner, opts)
    end

    def lease_renew(path, fence, ttl_ms, consistency: nil)
      opts = build_opts(consistency: consistency) || {}
      opts["ttl_ms"] = ttl_ms
      call("lease.renew", path, fence, opts)
    end

    def lease_release(path, fence, consistency: nil)
      call("lease.release", path, fence, build_opts(consistency: consistency))
    end

    # --- Lists ---

    def list_push(path, values, left: false, consistency: nil)
      opts = build_opts(consistency: consistency)
      if left
        opts ||= {}
        opts["left"] = true
      end
      call("list.push", path, values, opts)
    end

    def list_pop(path, left: false, consistency: nil)
      opts = build_opts(consistency: consistency)
      if left
        opts ||= {}
        opts["left"] = true
      end
      call("list.pop", path, nil, opts)
    end

    def list_range(path, start = 0, stop = -1, consistency: nil)
      opts = build_opts(consistency: consistency) || {}
      opts["start"] = start
      opts["stop"] = stop
      call("list.range", path, nil, opts)
    end

    def list_len(path, consistency: nil)
      call("list.len", path, nil, build_opts(consistency: consistency))
    end

    # --- Sets ---

    def set_add(path, members, consistency: nil)
      call("set.add", path, members, build_opts(consistency: consistency))
    end

    def set_rem(path, members, consistency: nil)
      call("set.rem", path, members, build_opts(consistency: consistency))
    end

    def set_members(path, consistency: nil)
      call("set.members", path, nil, build_opts(consistency: consistency))
    end

    def set_is_member?(path, member, consistency: nil)
      call("set.is_member", path, member, build_opts(consistency: consistency))
    end

    alias set_is_member set_is_member?

    def set_card(path, consistency: nil)
      call("set.card", path, nil, build_opts(consistency: consistency))
    end

    # --- Sorted Sets ---

    def zset_add(path, member_or_entries, score = nil, consistency: nil)
      entries =
        if !score.nil?
          [[member_or_entries, score.to_f]]
        else
          member_or_entries.map { |m, s| [m, s.to_f] }
        end
      call("zset.add", path, entries, build_opts(consistency: consistency))
    end

    def zset_rem(path, members, consistency: nil)
      arr = members.is_a?(Array) ? members : [members]
      call("zset.rem", path, arr, build_opts(consistency: consistency))
    end

    def zset_score(path, member, consistency: nil)
      call("zset.score", path, member, build_opts(consistency: consistency))
    end

    def zset_rank(path, member, reverse: false, consistency: nil)
      opts = build_opts(consistency: consistency) || {}
      opts["reverse"] = reverse
      call("zset.rank", path, member, opts)
    end

    def zset_range(path, start = 0, stop = -1, reverse: false, consistency: nil)
      opts = build_opts(consistency: consistency) || {}
      opts["start"] = start
      opts["stop"] = stop
      opts["reverse"] = reverse
      call("zset.range", path, nil, opts)
    end

    def zset_range_by_score(path, min: nil, max: nil, limit: nil, reverse: false, consistency: nil)
      opts = build_opts(consistency: consistency) || {}
      opts["min"] = min.to_f unless min.nil?
      opts["max"] = max.to_f unless max.nil?
      opts["limit"] = limit unless limit.nil?
      opts["reverse"] = true if reverse
      call("zset.range_by_score", path, nil, opts)
    end

    def zset_incr(path, member, delta, consistency: nil)
      opts = build_opts(consistency: consistency) || {}
      opts["delta"] = delta.to_f
      call("zset.incr", path, member, opts)
    end

    def zset_card(path, consistency: nil)
      call("zset.card", path, nil, build_opts(consistency: consistency))
    end

    def zset_pop_min(path, count: nil, consistency: nil)
      opts = build_opts(consistency: consistency)
      if count
        opts ||= {}
        opts["count"] = count
      end
      call("zset.pop_min", path, nil, opts)
    end

    def zset_pop_max(path, count: nil, consistency: nil)
      opts = build_opts(consistency: consistency)
      if count
        opts ||= {}
        opts["count"] = count
      end
      call("zset.pop_max", path, nil, opts)
    end

    # --- Streams ---

    def stream_add(path, payload = nil, max_len: nil, max_age_ms: nil, id: nil, consistency: nil)
      opts = build_opts(consistency: consistency) || {}
      opts["max_len"] = max_len unless max_len.nil?
      opts["max_age_ms"] = max_age_ms unless max_age_ms.nil?
      opts["id"] = id unless id.nil?
      call("stream.add", path, payload, opts.empty? ? nil : opts)
    end

    def stream_range(path, start: "-", stop: "+", count: nil, consistency: nil)
      opts = build_opts(consistency: consistency) || {}
      opts["start"] = start
      opts["end"] = stop
      opts["count"] = count unless count.nil?
      call("stream.range", path, nil, opts)
    end

    def stream_len(path, consistency: nil)
      call("stream.len", path, nil, build_opts(consistency: consistency))
    end

    def stream_trim(path, max_len: nil, max_age_ms: nil, consistency: nil)
      opts = build_opts(consistency: consistency) || {}
      opts["max_len"] = max_len unless max_len.nil?
      opts["max_age_ms"] = max_age_ms unless max_age_ms.nil?
      call("stream.trim", path, nil, opts.empty? ? nil : opts)
    end

    def stream_group_create(path, group, start: "$", mkstream: true, consistency: nil)
      opts = build_opts(consistency: consistency) || {}
      opts["group"] = group
      opts["start"] = start
      opts["mkstream"] = false unless mkstream
      call("stream.group.create", path, nil, opts)
    end

    def stream_group_read(path, group, consumer, count: 10, consistency: nil)
      opts = build_opts(consistency: consistency) || {}
      opts["group"] = group
      opts["consumer"] = consumer
      opts["count"] = count
      call("stream.group.read", path, nil, opts)
    end

    def stream_group_ack(path, group, ids, consistency: nil)
      opts = build_opts(consistency: consistency) || {}
      opts["group"] = group
      arr = ids.is_a?(Array) ? ids : [ids]
      call("stream.group.ack", path, arr, opts)
    end

    def stream_group_pending(path, group, consumer: nil, consistency: nil)
      opts = build_opts(consistency: consistency) || {}
      opts["group"] = group
      opts["consumer"] = consumer unless consumer.nil?
      call("stream.group.pending", path, nil, opts)
    end

    # --- Bloom Filters, HyperLogLogs, Time Series, Bitmaps ---

    def bloom_add(path, items, capacity: nil, error_rate: nil, consistency: nil)
      opts = build_opts(consistency: consistency) || {}
      opts["capacity"] = capacity unless capacity.nil?
      opts["error_rate"] = error_rate.to_f unless error_rate.nil?
      arr = items.is_a?(Array) ? items : [items]
      call("bloom.add", path, arr, opts.empty? ? nil : opts)
    end

    def bloom_exists?(path, item, consistency: nil)
      call("bloom.exists", path, item, build_opts(consistency: consistency))
    end

    alias bloom_exists bloom_exists?

    def bloom_info(path, consistency: nil)
      call("bloom.info", path, nil, build_opts(consistency: consistency))
    end

    def hll_add(path, items, consistency: nil)
      arr = items.is_a?(Array) ? items : [items]
      call("hll.add", path, arr, build_opts(consistency: consistency))
    end

    def hll_count(path, consistency: nil)
      call("hll.count", path, nil, build_opts(consistency: consistency))
    end

    def hll_merge(path, sources, consistency: nil)
      opts = build_opts(consistency: consistency) || {}
      opts["sources"] = sources
      call("hll.merge", path, nil, opts)
    end

    def ts_add(path, value, timestamp_ms: nil, max_len: nil, max_age_ms: nil, consistency: nil)
      opts = build_opts(consistency: consistency) || {}
      opts["timestamp_ms"] = timestamp_ms unless timestamp_ms.nil?
      opts["max_len"] = max_len unless max_len.nil?
      opts["max_age_ms"] = max_age_ms unless max_age_ms.nil?
      call("ts.add", path, value.to_f, opts.empty? ? nil : opts)
    end

    def ts_range(path, from_ms: nil, to_ms: nil, consistency: nil)
      opts = build_opts(consistency: consistency) || {}
      opts["from_ms"] = from_ms unless from_ms.nil?
      opts["to_ms"] = to_ms unless to_ms.nil?
      call("ts.range", path, nil, opts.empty? ? nil : opts)
    end

    def ts_latest(path, consistency: nil)
      call("ts.latest", path, nil, build_opts(consistency: consistency))
    end

    def ts_aggregate(path, agg, bucket_ms, from_ms: nil, to_ms: nil, consistency: nil)
      opts = build_opts(consistency: consistency) || {}
      opts["agg"] = agg
      opts["bucket_ms"] = bucket_ms
      opts["from_ms"] = from_ms unless from_ms.nil?
      opts["to_ms"] = to_ms unless to_ms.nil?
      call("ts.aggregate", path, nil, opts)
    end

    def ts_len(path, consistency: nil)
      call("ts.len", path, nil, build_opts(consistency: consistency))
    end

    def bit_get(path, offset, consistency: nil)
      opts = build_opts(consistency: consistency) || {}
      opts["offset"] = offset
      call("bit.get", path, nil, opts)
    end

    def bit_set(path, offset, value, consistency: nil)
      opts = build_opts(consistency: consistency) || {}
      opts["offset"] = offset
      call("bit.set", path, value, opts)
    end

    def bit_count(path, start: nil, stop: nil, consistency: nil)
      opts = build_opts(consistency: consistency) || {}
      opts["start"] = start unless start.nil?
      opts["end"] = stop unless stop.nil?
      call("bit.count", path, nil, opts.empty? ? nil : opts)
    end

    def bit_op(path, op, sources, consistency: nil)
      opts = build_opts(consistency: consistency) || {}
      opts["op"] = op
      opts["sources"] = sources
      call("bit.op", path, nil, opts)
    end

    # --- Secondary Indexes ---

    def index_create(name, prefix, field)
      call("index.create", prefix, nil, { "name" => name, "field" => field })
    end

    def index_drop(name)
      call("index.drop", nil, nil, { "name" => name })
    end

    def index_list
      call("index.list")
    end

    def index_query(name, value, include_values: false, consistency: nil)
      opts = build_opts(consistency: consistency) || {}
      opts["name"] = name
      opts["include_values"] = true if include_values
      call("index.query", nil, value, opts)
    end

    # --- Objects ---

    # Has an object do something (see `guides/OBJECTS.md` of the server). `path` ends with the name of the
    # method, and `arguments` is a map. Unless `consistency` says something else, this waits until the effects
    # are durable.
    #
    #   client.call_method("sales.shoes.reserve", { "quantity" => 2 })
    #
    # Raises `ClientError` with the code `REFUSED` if the method returned an error. Nothing has changed then.
    def call_method(path, arguments = nil, consistency: nil)
      call("call", path, Mapper.to_value(arguments), build_opts(consistency: consistency))
    end

    # Asks the gates whether what is at `path` already would be accepted. Changes nothing.
    def gate_check(path = ".", examples: 20)
      call("gate.check", path, nil, { "examples" => examples })
    end

    # --- Plugins ---

    # Uploads a component or its settings. Returns the hash that `plugin_attach` needs.
    def plugin_put(bytes)
      call("plugin.put", nil, Bytes.new(bytes))["digest"]
    end

    # Attaches a component to the objects at `pattern`, or replaces the one with the same pattern and name.
    # `component` and `settings` are hashes from `plugin_put`. Everything that isn't given stays as it is, also with
    # a new `component`. An empty text for `settings` removes them.
    #
    # Returns once all nodes use it, which can take more than 30 seconds. If it validates changes, everything that
    # is there already is checked first. If any of that is refused, this raises `ClientError` with the code
    # `INVALIDDATA` and changes nothing, unless `force` is true. See `guides/GATES.md` of the server for what the
    # result has.
    def plugin_attach(pattern, name, component = nil, settings = nil, report: nil, instructions: nil, isolated: nil, force: false)
      opts = { "pattern" => pattern, "name" => name }
      opts["component"] = component unless component.nil?
      opts["settings"] = settings unless settings.nil?
      opts["mode"] = report ? "report" : "enforce" unless report.nil?
      opts["instructions"] = instructions unless instructions.nil?
      opts["isolated"] = isolated unless isolated.nil?
      opts["force"] = true if force
      call("plugin.attach", nil, nil, opts)
    end

    # Goes back to the version of a plugin that was there before.
    def plugin_roll_back(pattern, name, force: false)
      opts = { "pattern" => pattern, "name" => name, "former" => true }
      opts["force"] = true if force
      call("plugin.attach", nil, nil, opts)
    end

    def plugin_detach(pattern, name)
      call("plugin.detach", nil, nil, { "pattern" => pattern, "name" => name })
    end

    # What is attached, and which nodes can use it.
    def plugin_list
      call("plugin.list")
    end

    # Deletes components and settings that aren't attached, and weren't until the last change. Returns their hashes.
    def plugin_prune
      call("plugin.prune")["deleted"]
    end

    private

    def build_opts(
      ttl_ms: nil,
      ttl_s: nil,
      idle_ttl_ms: nil,
      expires_at: nil,
      nx: false,
      xx: false,
      keep_ttl: false,
      if_version: nil,
      consistency: nil
    )
      opts = {}
      opts["consistency"] = consistency.to_s unless consistency.nil?
      opts["ttl_ms"] = ttl_ms unless ttl_ms.nil?
      opts["ttl_ms"] = ttl_s * 1000 unless ttl_s.nil?
      opts["idle_ttl_ms"] = idle_ttl_ms unless idle_ttl_ms.nil?
      opts["expires_at"] = expires_at unless expires_at.nil?
      opts["nx"] = true if nx
      opts["xx"] = true if xx
      opts["keep_ttl"] = true if keep_ttl
      opts["if_version"] = if_version unless if_version.nil?
      opts.empty? ? nil : opts
    end
  end
end
