# frozen_string_literal: true

require "securerandom"
require "set"
require "openssl"
require_relative "errors"
require_relative "frame"
require_relative "shard_router"
require_relative "write_id"
require_relative "client"
require_relative "commands"
require_relative "identified_client"

module Tremula
  # Topology-aware Tremula cluster client with automatic slot routing,
  # read-your-writes stickiness, and idempotent write retries (`write_id`).
  class ClusterClient
    include Commands

    READ_YOUR_WRITES_MS    = 1500
    ATTEMPTS               = 8
    PATIENCE_MS            = 30
    WATCH_MS               = 10
    MAX_REFRESH_BACKOFF_MS = 1000
    AVOID_MS               = 1000
    HEDGE_SECONDS          = 0.025
    TOPOLOGY_TIMEOUT       = 5.0
    CONNECT_TIMEOUT        = 2.0

    WRITE_OPS = Set[
      "set", "merge", "del", "incr", "decr", "incr_float", "toggle",
      "expire", "persist", "touch", "batch", "flush",
      "lease.acquire", "lease.renew", "lease.release",
      "list.push", "list.pop",
      "set.add", "set.rem",
      "zset.add", "zset.rem", "zset.incr", "zset.pop_min", "zset.pop_max",
      "stream.add", "stream.trim", "stream.group.create", "stream.group.read", "stream.group.ack",
      "bloom.add", "hll.add", "hll.merge", "ts.add", "bit.set", "bit.op", "call"
    ].freeze

    PLUGIN_CHANGES = Set["plugin.attach", "plugin.detach", "plugin.prune"].freeze
    private_constant :PLUGIN_CHANGES

    NodeInfo = Data.define(
      :id, :name, :host, :port, :leaving, :suspended,
      :since, :journal, :version, :formats, :tls_name
    ) do
      def self.from_hash(id, map)
        formats = map["formats"]
        range = formats.is_a?(Array) && formats.length >= 2 ? (formats[0]..formats[1]) : (1..1)
        new(
          id: id,
          name: map["name"] || id,
          host: map["host"],
          port: map["port"].to_i,
          leaving: !!map["leaving"],
          suspended: !!map["suspended"],
          since: map["since"].to_i,
          journal: !!map["journal"],
          version: map["version"].to_s,
          formats: range,
          tls_name: map["tls_name"]
        )
      end

      def self.seed(host, port)
        new(
          id: "seed #{host}:#{port}",
          name: "#{host}:#{port}",
          host: host,
          port: port,
          leaving: false,
          suspended: false,
          since: 0,
          journal: false,
          version: "",
          formats: 1..1,
          tls_name: nil
        )
      end
    end

    Placement = Data.define(:primary, :copies)

    # Immutable snapshot of cluster routing state.
    class TopologySnapshot
      attr_reader :epoch, :router, :nodes, :node_list, :slots, :written

      def initialize(epoch:, router:, nodes:, slots:, written: nil)
        @epoch = epoch
        @router = router
        @nodes = nodes
        @node_list = nodes.values.freeze
        @slots = slots
        @written = written || Array.new(slots.length, -1_000_000_000)
        @written_mutex = Mutex.new
      end

      def mark_written(slot, now_ms)
        return if slot.nil? || slot < 0 || slot >= @written.length

        @written_mutex.synchronize { @written[slot] = now_ms }
      end

      def last_written(slot)
        return -1_000_000_000 if slot.nil? || slot < 0 || slot >= @written.length

        @written_mutex.synchronize { @written[slot] }
      end
    end
    private_constant :TopologySnapshot

    # Shared connection pool keyed by node ID.
    class PeerPool
      def initialize(token:, tls:, tls_ca:, connect_timeout:)
        @token = token
        @tls = tls
        @tls_ca = tls_ca
        @connect_timeout = connect_timeout
        @mutex = Mutex.new
        @peers = {}
        @peer_mutexes = {}
        @closed = false
      end

      # Raises `NotSentError` once this is closed.
      def get(node)
        existing = @mutex.synchronize do
          raise NotSentError, "Client is closed" if @closed

          @peers[node.id]
        end
        return existing if existing && !existing.closed?

        node_mutex = @mutex.synchronize { @peer_mutexes[node.id] ||= Mutex.new }
        node_mutex.synchronize do
          current = @mutex.synchronize { @peers[node.id] }
          return current if current && !current.closed?

          client = connect(node)
          kept = @mutex.synchronize { @closed ? nil : @peers[node.id] = client }
          unless kept
            client.close
            raise NotSentError, "Client is closed"
          end
          client
        end
      end

      def drop(node_id)
        client = @mutex.synchronize do
          @peer_mutexes.delete(node_id)
          @peers.delete(node_id)
        end
        client&.close
      end

      def keep_only(valid_ids)
        valid_set = valid_ids.to_set
        removed = @mutex.synchronize do
          gone_ids = @peers.keys.reject { |id| valid_set.include?(id) }
          gone_ids.map do |id|
            @peer_mutexes.delete(id)
            @peers.delete(id)
          end
        end
        removed.compact.each(&:close)
      end

      def close_all
        clients = @mutex.synchronize do
          @closed = true
          all = @peers.values
          @peers.clear
          @peer_mutexes.clear
          all
        end
        clients.each(&:close)
      end

      private

      def connect(node)
        Client.new(
          host: node.host,
          port: node.port,
          tls: @tls,
          tls_ca: @tls_ca,
          tls_name: node.tls_name,
          token: @token,
          connect_timeout: @connect_timeout
        )
      end
    end
    private_constant :PeerPool

    def initialize(seeds:, token: nil, tls: false, tls_ca: nil, write_timeout: nil, connect_timeout: CONNECT_TIMEOUT)
      @seeds = normalize_seeds(seeds)
      raise ArgumentError, "ClusterClient requires at least one seed address" if @seeds.empty?

      @write_timeout = write_timeout
      @mutex = Mutex.new
      @snapshot = TopologySnapshot.new(
        epoch: 0,
        router: ShardRouter.new(slot_count: 1),
        nodes: {},
        slots: []
      )
      @failed = {}
      @run = SecureRandom.hex(8)
      @slot_write_ids = {}
      @nil_write_ids = WriteIds.new("#{@run}.all")
      @peers = PeerPool.new(token: token, tls: tls, tls_ca: tls_ca, connect_timeout: connect_timeout)
      @closed = false
      @refreshing_queue = nil
      @outstanding = {}
      @watch_thread = nil

      refresh!
    end

    def self.open(**kwargs)
      client = new(**kwargs)
      return client unless block_given?

      begin
        yield client
      ensure
        client.close
      end
    end

    # See `Client#with_identity`.
    def with_identity(identity)
      IdentifiedClusterClient.new(self, identity)
    end

    def epoch
      current_snapshot.epoch
    end

    def router
      current_snapshot.router
    end

    def nodes
      current_snapshot.node_list
    end

    def closed?
      @mutex.synchronize { @closed }
    end

    def close
      watch_thread = @mutex.synchronize do
        @closed = true
        t = @watch_thread
        @watch_thread = nil
        t
      end
      @peers.close_all
      watch_thread&.join(0.5) if watch_thread && watch_thread != Thread.current
      nil
    end

    # Fetches cluster topology from known nodes or seeds and updates the local routing table.
    def refresh!
      snap = current_snapshot
      now = monotonic_ms
      good, bad = snap.node_list.shuffle.partition { |n| !avoid?(n.id, now) }
      candidates = good + bad + @seeds.map { |h, p| NodeInfo.seed(h, p) }

      replies = Queue.new
      waiting = 0
      last_error = nil

      until candidates.empty? && waiting == 0
        if (node = candidates.shift)
          waiting += 1
          Thread.new(node) do |target_node|
            result =
              begin
                @peers.get(target_node).call(Request.new("cluster.topology"), timeout: TOPOLOGY_TIMEOUT)
              rescue StandardError => e
                e
              end
            replies.push(result)
          end
        end

        wait_time = candidates.empty? ? TOPOLOGY_TIMEOUT : HEDGE_SECONDS
        reply = replies.pop(timeout: wait_time)
        if reply.nil?
          break if candidates.empty?

          next
        end

        waiting -= 1
        if reply.is_a?(Hash) && reply.key?("slots")
          apply_topology(reply)
          return
        elsif reply.is_a?(Exception)
          last_error = reply
        end
      end

      raise(last_error || Error.new("Unable to reach any cluster node"))
    end

    # Executes a single command routed to the appropriate cluster node.
    def call(op_or_request, path = nil, value = nil, opts = nil, params: nil)
      request = Request.build(op_or_request, path, value, opts, params: params)
      return execute_write(request) if write_op?(request)

      attempts = 0
      sent_before = false
      loop do
        attempts += 1
        sent = false
        begin
          snap = current_snapshot
          slot = slot_of(request, snap.router)
          node = target(snap, request, slot, writes: false)
          return send_to(node) do |client|
            sent = true
            client.call(request)
          end
        rescue ClientError, IOError, SystemCallError, OpenSSL::SSL::SSLError, NotSentError => e
          sent &&= !e.is_a?(NotSentError)
          sent_before ||= sent
          raise_honestly(e, sent_before) if !temporary_error?(e) || attempts >= ATTEMPTS || closed?
          raise if roll_back?(request) && sent
        end
        try_elsewhere(attempts)
      end
    end

    # Sends requests concurrently to their owning nodes and returns results in order.
    # Requests for the same slot execute in order.
    def pipeline(requests)
      coerced = requests.map { |req| Request.coerce(req) }
      results = Array.new(coerced.length)
      return results if coerced.empty?

      snap = current_snapshot
      slots = coerced.map { |req| slot_of(req, snap.router) }
      remaining = (0...coerced.length).to_a
      sent_before = false

      with_write_ids(coerced, slots) do |identified|
        repeat_until_done(-> { sent_before }) do
          cur = current_snapshot
          cur_slots = cur.router.equal?(snap.router) ? slots : coerced.map { |req| slot_of(req, cur.router) }
          remaining, error, sent = run_groups(cur, identified, cur_slots, remaining, results)
          sent_before ||= sent
          raise error if error
        end
      end

      # Only requests that mustn't be repeated leave an error here.
      results.each { |result| raise result if result.is_a?(Exception) }
    end

    private

    def normalize_seeds(seeds)
      seeds.map do |entry|
        case entry
        when Array
          [entry[0].to_s, entry[1].to_i]
        when String
          host, port = entry.split(":", 2)
          [host, (port || Client::DEFAULT_PORT).to_i]
        else
          raise ArgumentError, "Invalid seed entry: #{entry.inspect}"
        end
      end
    end

    def monotonic_ms
      Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)
    end

    def current_snapshot
      @mutex.synchronize { @snapshot }
    end

    def write_op?(request)
      WRITE_OPS.include?(request.op)
    end

    # Going back to the former version of a plugin exchanges the two, so doing it twice undoes it. It is only
    # repeated if it certainly wasn't sent: even after `TRYAGAIN`, it may have happened.
    def roll_back?(request)
      return false unless request.op == "plugin.attach" && request.opts

      request.opts.any? { |key, value| key.to_s == "former" && value }
    end

    # In a pipeline, none of these is repeated once it may have been sent, because that could undo a later one.
    def changes_plugins?(request)
      PLUGIN_CHANGES.include?(request.op)
    end

    # `NotSentError` promises that nothing has happened, which an earlier attempt or another request may belie.
    def raise_honestly(error, sent)
      raise error unless sent && error.is_a?(NotSentError)

      raise IOError, error.message
    end

    def temporary_error?(ex)
      ex.is_a?(IOError) ||
        ex.is_a?(SystemCallError) ||
        ex.is_a?(OpenSSL::SSL::SSLError) ||
        ex.is_a?(NotSentError) ||
        (ex.is_a?(ClientError) && ex.code == "TRYAGAIN")
    end

    def execute_write(request)
      snap = current_snapshot
      slot = slot_of(request, snap.router)
      sent = false
      with_write_ids([request], [slot]) do |identified|
        repeat_until_done(-> { sent }) do
          cur = current_snapshot
          cur_slot = cur.router.equal?(snap.router) ? slot : slot_of(request, cur.router)
          node = target(cur, request, cur_slot, writes: true)
          result = send_to(node) do |client|
            client.call(identified[0])
          rescue NotSentError
            raise
          rescue StandardError
            sent = true
            raise
          end
          cur.mark_written(cur_slot, monotonic_ms) if cur_slot
          return result
        end
      end
    end

    def run_groups(snap, requests, slots, indices, results)
      groups = by_target(snap, requests, slots, indices)
      failed = []
      temporary = nil
      final = nil
      any_sent = false

      done = Queue.new
      groups.each do |node, group|
        batch = group.map { |i| requests[i] }
        run = -> { done.push([group, *run_group(node, batch)]) }
        groups.size == 1 ? run.call : Thread.new(&run)
      end
      groups.size.times do
        group, outcomes, sent = done.pop
        any_sent ||= sent && !outcomes.all?(NotSentError)
        error = nil
        again = []
        group.zip(outcomes) do |idx, outcome|
          failed_unsent = outcome.is_a?(Exception) && (!sent || outcome.is_a?(NotSentError))
          if changes_plugins?(requests[idx]) && !failed_unsent
            # What happens to the others doesn't matter for this one.
            results[idx] = outcome
            next
          end
          again << idx
          if outcome.is_a?(Exception)
            error ||= outcome
          else
            results[idx] = outcome
          end
        end
        next unless error

        if temporary_error?(error)
          temporary = error
          failed.concat(again)
        else
          final = error
        end
      end

      now = monotonic_ms
      indices.each do |i|
        if write_op?(requests[i]) && !slots[i].nil?
          snap.mark_written(slots[i], now)
        end
      end

      raise final if final

      [failed.sort, temporary, any_sent]
    end

    def by_target(snap, requests, slots, indices)
      written_slots = Set.new
      indices.each do |i|
        # Changes of plugins have no slot, but an order.
        written_slots.add(slots[i]) if write_op?(requests[i]) || changes_plugins?(requests[i])
      end

      slot_targets = {}
      groups = {}
      indices.each do |i|
        slot = slots[i]
        node =
          if written_slots.include?(slot)
            slot_targets[slot] ||= target(snap, requests[i], slot, writes: true)
          else
            target(snap, requests[i], slot, writes: false)
          end
        (groups[node] ||= []) << i
      end
      groups
    end

    # Returns an outcome for each request, and whether they may have been sent.
    def run_group(node, requests)
      sent = false
      outcomes = nil
      send_to(node) do |client|
        sent = true
        outcomes = client.pipeline_outcomes(requests)
        lost = outcomes.find { |outcome| outcome.is_a?(Exception) && !outcome.is_a?(ClientError) && temporary_error?(outcome) }
        # So that this node is avoided.
        raise lost if lost
      end
      [outcomes, sent]
    rescue StandardError => e
      [outcomes || Array.new(requests.length, e), sent]
    end

    # `sent` tells whether something was sent in an earlier attempt.
    def repeat_until_done(sent)
      deadline = @write_timeout ? monotonic_ms + (@write_timeout * 1000).to_i : nil
      attempts = 0
      loop do
        attempts += 1
        begin
          yield
          return
        rescue ClientError, IOError, SystemCallError, OpenSSL::SSL::SSLError, NotSentError => e
          raise_honestly(e, sent.call) if !temporary_error?(e) || closed? || (deadline && monotonic_ms > deadline)
        end
        try_elsewhere(attempts)
      end
    end

    def try_elsewhere(attempts)
      if attempts > 1
        max_ms = [250, 5 << [attempts, 6].min].min
        sleep(rand(1..max_ms) / 1000.0)
      end
      refresh_together
    end

    def refresh_together
      queue, mine = @mutex.synchronize do
        if @refreshing_queue
          [@refreshing_queue, false]
        else
          q = Queue.new
          @refreshing_queue = q
          [q, true]
        end
      end

      unless mine
        queue.pop
        return
      end

      begin
        refresh!
      rescue IOError, SystemCallError, OpenSSL::SSL::SSLError, Error
        # Next attempt will retry topology refresh.
      ensure
        @mutex.synchronize { @refreshing_queue = nil }
        queue.close
      end
    end

    def send_to(node)
      token = Object.new
      now = monotonic_ms
      @mutex.synchronize do
        @outstanding[token] = now
        start_watcher_locked
      end

      begin
        yield @peers.get(node)
      rescue IOError, SystemCallError, OpenSSL::SSL::SSLError, NotSentError
        record_failure(node.id)
        @peers.drop(node.id)
        raise
      ensure
        @mutex.synchronize { @outstanding.delete(token) }
      end
    end

    def start_watcher_locked
      return if @closed || (@watch_thread && @watch_thread.alive?)

      @watch_thread = Thread.new { watch_outstanding }
      @watch_thread.report_on_exception = false
    end

    def watch_outstanding
      idle = 0
      backoff = WATCH_MS
      last_refresh = 0

      loop do
        sleep(WATCH_MS / 1000.0)
        now = monotonic_ms
        state = @mutex.synchronize do
          break :stop if @closed

          if @outstanding.empty?
            idle += 1
            if idle > 50
              @watch_thread = nil
              :stop
            else
              backoff = WATCH_MS
              :idle
            end
          else
            idle = 0
            oldest = @outstanding.each_value.min
            (now - oldest) > PATIENCE_MS ? :late : :ok
          end
        end

        return if state == :stop
        next if state == :idle

        if state == :late
          if (now - last_refresh) >= backoff
            last_refresh = now
            refresh_together
            backoff = [backoff * 2, MAX_REFRESH_BACKOFF_MS].min
          end
        else
          backoff = WATCH_MS
        end
      end
    end

    def record_failure(node_id)
      now = monotonic_ms
      @mutex.synchronize { @failed[node_id] = now }
    end

    def avoid?(node_id, now)
      failed_at = @mutex.synchronize { @failed[node_id] }
      return false unless failed_at

      (now - failed_at) < AVOID_MS
    end

    def with_write_ids(requests, slots)
      taken = []
      identified = requests.each_with_index.map do |req, idx|
        if !write_op?(req) || (req.opts && req.opts.key?("write_id"))
          req
        else
          ids = write_ids_for(slots[idx])
          wid = ids.take
          taken << [ids, wid]
          wid.attach(req)
        end
      end
      yield identified
    ensure
      taken&.each { |ids, wid| ids.answered(wid) }
    end

    def write_ids_for(slot)
      return @nil_write_ids if slot.nil?

      @mutex.synchronize do
        @slot_write_ids[slot] ||= WriteIds.new("#{@run}.#{slot}")
      end
    end

    def slot_of(request, router)
      if request.path.is_a?(String) && request.op != "batch"
        return router.route(request.path).slot
      end

      each_request_path(request) do |p|
        return router.route(p).slot
      end
      nil
    end

    def each_request_path(request)
      yield request.path if request.path.is_a?(String)
      sources = request.opts && request.opts["sources"]
      sources.each { |s| yield s if s.is_a?(String) } if sources.is_a?(Array)
      return unless request.op == "batch"

      guards = request.opts && request.opts["guards"]
      if guards.is_a?(Array)
        guards.each do |g|
          yield g["path"] if g.is_a?(Hash) && g["path"].is_a?(String)
        end
      end
      if request.value.is_a?(Array)
        request.value.each do |nested|
          next unless nested.is_a?(Array)

          yield nested[1] if nested[1].is_a?(String)
          nested_opts = nested[3]
          if nested_opts.is_a?(Hash) && nested_opts["sources"].is_a?(Array)
            nested_opts["sources"].each { |s| yield s if s.is_a?(String) }
          end
        end
      end
    end

    def target(snap, request, slot, writes:)
      primary_only = writes || (request.opts && request.opts["consistency"] == "primary")
      now = monotonic_ms
      if slot && (placement = snap.slots[slot])
        primary_only ||= (now - snap.last_written(slot)) < READ_YOUR_WRITES_MS
        id = primary_only ? placement.primary : placement.copies.sample
        node = id ? snap.nodes[id] : nil
        return node if node && !avoid?(node.id, now)
      end

      good = snap.node_list.reject { |n| avoid?(n.id, now) }
      (good.empty? ? snap.node_list : good).sample || raise(Error, "No cluster nodes available")
    end

    def apply_topology(topology)
      rules = {}
      (topology["rules"] || {}).each { |prefix, depth| rules[prefix.to_s] = depth.to_i }
      router = ShardRouter.new(
        slot_count: topology["slot_count"].to_i,
        default_depth: topology["default_depth"].to_i,
        rules: rules
      )

      nodes = {}
      (topology["nodes"] || {}).each do |id, raw|
        info = NodeInfo.from_hash(id, raw)
        nodes[id] = info unless info.suspended
      end

      slots = (topology["slots"] || []).map do |raw|
        primary = raw["primary"]
        copies = (raw["in_sync"] || []).dup
        copies << primary if primary
        copies.select! { |id| nodes.key?(id) }
        copies.uniq!
        Placement.new(primary: primary, copies: copies)
      end

      epoch = topology["epoch"].to_i
      @mutex.synchronize do
        return if epoch < @snapshot.epoch || nodes.empty?

        written = @snapshot.written.length == slots.length ? @snapshot.written : nil
        @failed.select! { |id, _| nodes.key?(id) }
        @snapshot = TopologySnapshot.new(
          epoch: epoch,
          router: router,
          nodes: nodes,
          slots: slots,
          written: written
        )
      end

      @peers.keep_only(nodes.keys)
    end
  end
end
