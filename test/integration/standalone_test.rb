# frozen_string_literal: true

require "test_helper"

class StandaloneIntegrationTest < Minitest::Test
  include TremulaTestHelpers

  def test_full_standalone_operations_and_subscriptions
    port = free_port
    pid = spawn_tremula(port: port, args: ["--allow-unauthenticated"])

    Tremula::Client.open(host: "127.0.0.1", port: port) do |c|
      # Connection & admin
      assert_equal "pong", c.ping
      assert_equal "hi", c.ping("hi")

      hello = c.hello
      assert_equal "tremula", hello["server"]
      assert_equal 1, hello["wire_version"]
      assert_equal "cbor", hello["encoding"]

      assert_kind_of Hash, c.info
      assert_kind_of Hash, c.metrics
      assert_equal 0, c.dbsize

      # Tree CRUD, metadata, merge, children, exists, type
      assert_equal true, c.set("users.42", { "name" => "Ada", "role" => "admin", "score" => 10 })
      assert_equal "Ada", c.get("users.42.name")
      assert_equal true, c.exists?("users.42.name")
      assert_equal "string", c.type("users.42.name")
      assert_equal %w[name role score].sort, c.children("users.42").sort

      meta = c.get_meta("users.42.name")
      assert_equal "Ada", meta["value"]
      assert_kind_of Integer, meta["version"]
      assert_equal(-1, meta["pttl"])

      # Conditional set: nx / xx / if_version
      assert_equal false, c.set("users.42.name", "Other", nx: true)
      assert_equal true, c.set("users.42.name", "Ada Lovelace", xx: true, if_version: meta["version"])
      assert_equal false, c.set("users.42.name", "Stale", if_version: meta["version"])
      assert_equal "Ada Lovelace", c.get("users.42.name")

      # Merge
      assert_equal true, c.merge("users.42", { "lang" => "Ruby", "score" => 20 })
      assert_equal "Ruby", c.get("users.42.lang")
      assert_equal 20, c.get("users.42.score")
      assert_equal "admin", c.get("users.42.role")

      # Filter query
      c.set("cart", [
        { "sku" => "A1", "qty" => 1 },
        { "sku" => "B2", "qty" => 3 },
        { "sku" => "C3", "qty" => 5 }
      ])
      assert_equal %w[B2 C3], c.get("cart[?(@.qty > 1)].sku")

      # Numeric & boolean mutations
      assert_equal 1, c.incr("counters.hits")
      assert_equal 6, c.incr("counters.hits", 5)
      assert_equal 5, c.decr("counters.hits")
      assert_equal 2, c.decr("counters.hits", 3)
      assert_in_delta 1.5, c.incr_float("counters.ratio", 1.5), 1e-9
      assert_in_delta 4.0, c.incr_float("counters.ratio", 2.5), 1e-9
      assert_equal true, c.toggle("flags.beta")
      assert_equal false, c.toggle("flags.beta")

      # TTL / expire / persist / touch
      assert_equal true, c.set("ephemeral.k", "v")
      assert_equal true, c.expire("ephemeral.k", ttl_ms: 30_000)
      pttl = c.pttl("ephemeral.k")
      assert pttl > 0 && pttl <= 30_000, "Expected pttl in (0, 30000], got #{pttl}"
      assert c.ttl("ephemeral.k") > 0
      assert_equal true, c.touch("ephemeral.k")
      assert_equal true, c.persist("ephemeral.k")
      assert_equal(-1, c.pttl("ephemeral.k"))

      # Delete
      assert_equal 1, c.del("ephemeral.k")
      assert_equal false, c.exists?("ephemeral.k")
      assert_equal(-2, c.pttl("ephemeral.k"))

      # Batch with passing & failing guards
      c.set("acct.balance", 100)
      ok_batch = c.batch(
        [
          ["decr", "acct.balance", 30],
          ["incr", "acct.spent", 30]
        ],
        guards: [{ "path" => "acct.balance", "op" => ">=", "value" => 30 }]
      )
      assert_equal true, ok_batch["committed"]
      assert_equal [70, 30], ok_batch["results"]

      fail_batch = c.batch(
        [["decr", "acct.balance", 500]],
        guards: [{ "path" => "acct.balance", "op" => ">=", "value" => 500 }]
      )
      assert_equal false, fail_batch["committed"]
      assert_equal 0, fail_batch["failed_guard"]
      assert_equal 70, c.get("acct.balance")

      # Leases
      acq = c.lease_acquire("locks.job1", 10_000, "worker-a")
      assert_equal true, acq["acquired"]
      assert_equal "worker-a", acq["owner"]
      fence1 = acq["fence"]

      contend = c.lease_acquire("locks.job1", 10_000, "worker-b")
      assert_equal false, contend["acquired"]

      renewed = c.lease_renew("locks.job1", fence1, 15_000)
      assert_equal true, renewed["renewed"]
      fence2 = renewed["fence"]
      assert fence2 > fence1

      assert_equal true, c.lease_release("locks.job1", fence2)

      # Lists
      assert_equal 2, c.list_push("lists.q", %w[b c])
      assert_equal 3, c.list_push("lists.q", ["a"], left: true)
      assert_equal 3, c.list_len("lists.q")
      assert_equal %w[a b c], c.list_range("lists.q", 0, -1)
      assert_equal "a", c.list_pop("lists.q", left: true)
      assert_equal "c", c.list_pop("lists.q")

      # Sets (CBOR Tag 258 -> Ruby Set)
      assert_equal 3, c.set_add("sets.tags", %w[ruby crystal go])
      assert_equal 3, c.set_card("sets.tags")
      assert_equal true, c.set_is_member?("sets.tags", "ruby")
      members = c.set_members("sets.tags")
      assert_instance_of Set, members
      assert_equal Set["ruby", "crystal", "go"], members
      assert_equal 1, c.set_rem("sets.tags", ["go"])
      assert_equal 2, c.set_card("sets.tags")

      # Sorted sets
      assert_equal 1, c.zset_add("lb.scores", "alice", 10.0)
      assert_equal 2, c.zset_add("lb.scores", [["bob", 25.0], ["carol", 15.0]])
      assert_equal 3, c.zset_card("lb.scores")
      assert_in_delta 15.0, c.zset_score("lb.scores", "carol"), 1e-9
      assert_equal 1, c.zset_rank("lb.scores", "carol")
      assert_equal 0, c.zset_rank("lb.scores", "bob", reverse: true)
      assert_equal %w[bob carol alice], c.zset_range("lb.scores", 0, -1, reverse: true).map { |e| e["member"] }
      assert_equal %w[alice carol], c.zset_range_by_score("lb.scores", min: 10.0, max: 20.0).map { |e| e["member"] }
      assert_in_delta 30.0, c.zset_incr("lb.scores", "alice", 20.0), 1e-9
      popped_max = c.zset_pop_max("lb.scores", count: 1)
      assert_equal "alice", popped_max[0]["member"]
      popped_min = c.zset_pop_min("lb.scores", count: 1)
      assert_equal "carol", popped_min[0]["member"]
      assert_equal 1, c.zset_rem("lb.scores", ["bob"])
      assert_equal 0, c.zset_card("lb.scores")

      # Streams + consumer groups
      id1 = c.stream_add("events.orders", { "order" => 1 })
      id2 = c.stream_add("events.orders", { "order" => 2 })
      id3 = c.stream_add("events.orders", { "order" => 3 })
      assert_equal 3, c.stream_len("events.orders")
      entries = c.stream_range("events.orders")
      assert_equal [id1, id2, id3], entries.map { |e| e["id"] }

      assert_equal true, c.stream_group_create("events.orders", "workers", start: "0-0")
      delivered = c.stream_group_read("events.orders", "workers", "c1", count: 2)
      assert_equal 2, delivered.length
      pending = c.stream_group_pending("events.orders", "workers")
      assert_equal 2, pending.length
      assert_equal 2, c.stream_group_ack("events.orders", "workers", delivered.map { |e| e["id"] })
      assert_equal 0, c.stream_group_pending("events.orders", "workers").length
      assert_equal 1, c.stream_trim("events.orders", max_len: 2)
      assert_equal 2, c.stream_len("events.orders")

      # Bloom filter
      assert_equal 2, c.bloom_add("bf.seen", %w[alpha beta], capacity: 1000, error_rate: 0.01)
      assert_equal true, c.bloom_exists?("bf.seen", "alpha")
      assert_equal false, c.bloom_exists?("bf.seen", "never-added")
      binfo = c.bloom_info("bf.seen")
      assert_equal 2, binfo["count"]

      # HyperLogLog
      assert_equal true, c.hll_add("hll.a", %w[u1 u2 u3])
      assert_equal true, c.hll_add("hll.b", %w[u3 u4 u5])
      assert_in_delta 3, c.hll_count("hll.a"), 1
      merged_count = c.hll_merge("hll.merged", %w[hll.a hll.b])
      assert_in_delta 5, merged_count, 1

      # Time series
      c.ts_add("ts.cpu", 10.0, timestamp_ms: 1000)
      c.ts_add("ts.cpu", 20.0, timestamp_ms: 1500)
      c.ts_add("ts.cpu", 40.0, timestamp_ms: 2500)
      assert_equal 3, c.ts_len("ts.cpu")
      assert_equal [2500, 40.0], c.ts_latest("ts.cpu")
      assert_equal 3, c.ts_range("ts.cpu", from_ms: 1000, to_ms: 3000).length
      agg = c.ts_aggregate("ts.cpu", "avg", 1000)
      assert_equal [[1000, 15.0], [2000, 40.0]], agg

      # Bitmaps
      assert_equal 0, c.bit_set("bits.a", 1, 1)
      assert_equal 0, c.bit_set("bits.a", 3, 1)
      assert_equal 1, c.bit_get("bits.a", 1)
      assert_equal 0, c.bit_get("bits.a", 2)
      assert_equal 2, c.bit_count("bits.a")
      c.bit_set("bits.b", 3, 1)
      c.bit_set("bits.b", 5, 1)
      assert c.bit_op("bits.and", "and", %w[bits.a bits.b]) >= 1
      assert_equal 1, c.bit_count("bits.and")
      assert_equal 1, c.bit_get("bits.and", 3)

      # Secondary indexes
      c.set("people.p1", { "email" => "ada@example.com", "name" => "Ada" })
      c.set("people.p2", { "email" => "grace@example.com", "name" => "Grace" })
      desc = c.index_create("by_email", "people", "email")
      assert_equal "by_email", desc["name"]
      assert_includes c.index_list.map { |i| i["name"] }, "by_email"
      assert_equal ["people.p1"], c.index_query("by_email", "ada@example.com")
      with_vals = c.index_query("by_email", "ada@example.com", include_values: true)
      assert_equal "Ada", with_vals["people.p1"]["name"]
      assert_equal true, c.index_drop("by_email")

      # Memory & sharding admin
      assert c.memory_usage("users.42") > 0
      assert c.memory_stats["used_bytes"] > 0
      assert_kind_of Array, c.memory_top(limit: 5)
      assert_equal true, c.shard_set_depth("custom_ns", 2)
      assert_equal 2, c.shard_rules["custom_ns"]
      assert_equal "custom_ns.k1", c.shard_route("custom_ns.k1.v")["owner_key"]
      assert_equal true, c.shard_del_depth("custom_ns")
      assert_kind_of Array, c.shard_stats

      # Prepared path handle ("PH")
      handle = c.prepare_path("users.42.name")
      assert_equal Encoding::BINARY, handle.encoding
      assert_equal 6, handle.bytesize
      assert handle.start_with?("PH".b)
      assert_equal "Ada Lovelace", c.get(handle)
      assert_equal true, c.set(handle, "Ada B.")
      assert_equal "Ada B.", c.get("users.42.name")

      # Pipeline
      pipe_res = c.pipeline([
        ["set", "pipe.x", 10],
        ["incr", "pipe.x", 5],
        Tremula::Request.new("get", "pipe.x")
      ])
      assert_equal [true, 15, 15], pipe_res

      # NO_REPLY fire-and-forget
      c.send_no_reply("incr", "noreply.count", 7)
      assert_equal 7, c.get("noreply.count")

      # Live Subscriptions: watch, stream_follow, live_query, unsubscribe
      watch_sub = c.watch("watched")
      assert_equal({ "path" => "watched" }, watch_sub.ack)
      c.set("watched.k", 123)
      ev = watch_sub.receive(timeout: 2.0)
      assert_equal "watch", ev["kind"]
      assert_equal "change", ev["event"]
      assert_equal "watched.k", ev["path"]
      assert_equal 123, ev["value"]
      assert_equal true, c.unsubscribe(watch_sub)
      assert watch_sub.closed?
      assert_equal false, c.unsubscribe(watch_sub)

      follow_sub = c.stream_follow("events.live", after: "$")
      sid = c.stream_add("events.live", { "msg" => "hello" })
      sev = follow_sub.receive(timeout: 2.0)
      assert_equal "stream", sev["kind"]
      assert_equal "entry", sev["event"]
      assert_equal sid, sev["id"]
      assert_equal({ "msg" => "hello" }, sev["payload"])
      assert_equal true, c.unsubscribe(follow_sub)

      c.set("lq.items", [{ "n" => 1 }, { "n" => 10 }])
      lq_sub = c.live_query("lq.items[?(@.n > 5)].n")
      init_ev = lq_sub.receive(timeout: 2.0)
      assert_equal "live_query", init_ev["kind"]
      assert_equal "initial", init_ev["event"]
      assert_equal [10], init_ev["value"]

      c.set("lq.items", [{ "n" => 1 }, { "n" => 10 }, { "n" => 20 }])
      upd_ev = lq_sub.receive(timeout: 2.0)
      assert_equal "live_query", upd_ev["kind"]
      assert_equal "update", upd_ev["event"]
      assert_equal [10, 20], upd_ev["value"]
      assert_equal true, c.unsubscribe(lq_sub)

      # Error handling: WRONGTYPE & INVALIDPATH
      err_wt = assert_raises(Tremula::WrongTypeError) { c.list_push("users.42.name", ["x"]) }
      assert_equal "WRONGTYPE", err_wt.code

      err_ip = assert_raises(Tremula::InvalidPathError) { c.get("invalid..[path") }
      assert_equal "INVALIDPATH", err_ip.code

      # Binary bytes & Time (Tag 0) round-trip
      bin_val = Tremula::Bytes.new("\x00\x01\xfe\xff".b)
      assert_equal true, c.set("types.bin", bin_val)
      got_bin = c.get("types.bin")
      assert_equal Encoding::BINARY, got_bin.encoding
      assert_equal bin_val, got_bin

      ts_val = Time.utc(2026, 1, 2, 3, 4, 5)
      assert_equal true, c.set("types.time", ts_val)
      assert_equal ts_val, c.get("types.time")

      # Concurrent multiplexed calls on a single Client connection
      results = Array.new(8)
      threads = 8.times.map do |i|
        Thread.new do
          c.set("conc.k#{i}", i * 10)
          results[i] = c.get("conc.k#{i}")
        end
      end
      threads.each(&:join)
      assert_equal (0...8).map { |i| i * 10 }, results

      # Flush
      assert_equal true, c.flush
      assert_equal 0, c.dbsize
    end

    # Calling on a closed client raises NotSentError
    closed_client = Tremula::Client.new(host: "127.0.0.1", port: port)
    closed_client.close
    assert closed_client.closed?
    assert_raises(Tremula::NotSentError) { closed_client.ping }
  ensure
    stop_process(pid)
  end

  def test_acl_authentication
    port = free_port
    pid = spawn_tremula(port: port, args: ["--acl=secret:admin:*=rwsa"])

    # Unauthenticated client gets NOAUTH on data commands
    Tremula::Client.open(host: "127.0.0.1", port: port) do |c|
      assert_equal "pong", c.ping
      err = assert_raises(Tremula::ClientError) { c.get("foo") }
      assert_equal "NOAUTH", err.code

      auth_res = c.auth("secret")
      assert_equal true, auth_res["authenticated"]
      assert_equal "admin", auth_res["name"]
      assert_equal true, c.set("foo", "bar")
      assert_equal "bar", c.get("foo")
    end

    # Auto-auth via token option on Client.new
    Tremula::Client.open(host: "127.0.0.1", port: port, token: "secret") do |c|
      assert_equal "bar", c.get("foo")
    end

    # Wrong token fails during connect and closes client
    err = assert_raises(Tremula::ClientError) do
      Tremula::Client.new(host: "127.0.0.1", port: port, token: "wrong")
    end
    assert_equal "NOAUTH", err.code
  ensure
    stop_process(pid)
  end

  class MappedCartItem
    include Tremula::Model

    attribute :sku, String
    attribute :qty, Integer, default: 1
  end

  class MappedSession
    include Tremula::Model

    attribute :user_name, String, as: "user_name"
    attribute :views, Integer, default: 0
    attribute :active, :boolean, default: true
    attribute :tags, Set, of: String
    attribute :cart, Array, of: MappedCartItem
    attribute :created_at, Time, optional: true
  end

  ProfileData = Data.define(:name, :score, :verified)
  EndpointStruct = Struct.new(:host, :port, keyword_init: true)

  def test_object_mapping_models_data_and_struct
    port = free_port
    pid = spawn_tremula(port: port, args: ["--allow-unauthenticated"])

    Tremula::Client.open(host: "127.0.0.1", port: port) do |c|
      ts = Time.utc(2026, 3, 15, 12, 30, 0)
      session = MappedSession.new(
        user_name: "Ada",
        views: 0,
        active: true,
        tags: Set["ruby", "vip"],
        cart: [
          MappedCartItem.new(sku: "BOOK-1", qty: 1),
          MappedCartItem.new(sku: "MECH-KB", qty: 2)
        ],
        created_at: ts
      )

      # Store nested Model and surgically mutate a single sub-field
      assert_equal true, c.set("sessions.s1", session)
      assert_equal 1, c.incr("sessions.s1.views")

      loaded = c.get("sessions.s1", as: MappedSession)
      assert_instance_of MappedSession, loaded
      assert_equal "Ada", loaded.user_name
      assert_equal 1, loaded.views
      assert_equal true, loaded.active
      assert_equal Set["ruby", "vip"], loaded.tags
      assert_equal 2, loaded.cart.length
      assert_instance_of MappedCartItem, loaded.cart[0]
      assert_equal [MappedCartItem.new(sku: "BOOK-1", qty: 1), MappedCartItem.new(sku: "MECH-KB", qty: 2)], loaded.cart
      assert_equal ts, loaded.created_at

      # get_as explicit form and missing key -> nil
      assert_equal loaded, c.get_as("sessions.s1", MappedSession)
      assert_nil c.get("sessions.nonexistent", as: MappedSession)

      # Filter query mapped directly into typed Array of models
      multi_qty = c.get("sessions.s1.cart[?(@.qty > 1)]", as: [MappedCartItem])
      assert_equal [MappedCartItem.new(sku: "MECH-KB", qty: 2)], multi_qty

      # Data.define round-trip + merge
      profile = ProfileData.new(name: "Grace", score: 100, verified: true)
      assert_equal true, c.set("profiles.p1", profile)
      assert_equal profile, c.get("profiles.p1", as: ProfileData)

      assert_equal true, c.merge("profiles.p1", ProfileData.new(name: "Grace Hopper", score: 150, verified: true))
      assert_equal ProfileData.new(name: "Grace Hopper", score: 150, verified: true), c.get_as("profiles.p1", ProfileData)

      # Struct round-trip
      endpoint = EndpointStruct.new(host: "10.0.0.5", port: 7420)
      assert_equal true, c.set("endpoints.primary", endpoint)
      assert_equal endpoint, c.get("endpoints.primary", as: EndpointStruct)
    end
  ensure
    stop_process(pid)
  end
end
