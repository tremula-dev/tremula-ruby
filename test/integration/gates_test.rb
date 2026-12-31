# frozen_string_literal: true

require "test_helper"

# With gates that decide about access, and components that are attached while the cluster is in use.
class GatesIntegrationTest < Minitest::Test
  include TremulaTestHelpers

  # Both are from `spec/objects` of the server. The settings of the first are the name of what it does.
  GATEKEEPER = File.expand_path("../fixtures/gatekeeper.wasm", __dir__)
  PROBE = File.expand_path("../fixtures/probe.wasm", __dir__)

  def with_nodes(count)
    require_tremula_bin!
    dir = Dir.mktmpdir("tremula-ruby-gates-")
    pids = []
    classes = { "orders.*" => "rules", "items.*" => "public" }.map do |pattern, mode|
      File.write(File.join(dir, mode), mode)
      "--object-class=#{pattern}=#{GATEKEEPER},settings=#{File.join(dir, mode)}"
    end
    ports = Array.new(count) do |i|
      free_port.tap do |port|
        pids << spawn_tremula(port: port, args: [
          "--store=file://#{dir}/store", "--no-journal", "--node-name=node#{i}", "--allow-unauthenticated",
          "--shard-depth=orders=2", "--shard-depth=items=2", "--object-class=probe.*=#{PROBE}", *classes
        ])
      end
    end
    wait_until(timeout: 20.0) do
      ports.all? do |port|
        Tremula::Client.open(host: "127.0.0.1", port: port) do |probe|
          topology = probe.cluster_topology
          topology["nodes"].size == count && topology["slots"].none? { |slot| slot["primary"].nil? }
        end
      end
    rescue StandardError
      false
    end
    yield ports
  ensure
    pids&.each { |pid| stop_process(pid) }
    FileUtils.rm_rf(dir) if dir
  end

  def assert_code(code, &block)
    error = assert_raises(Tremula::ClientError, &block)
    assert_equal code, error.code
    error
  end

  def check_access(app)
    ann = app.with_identity("ann")
    bob = app.with_identity("bob")
    8.times do |i|
      order = "orders.o#{i}"
      app.set(order, { "state" => "new", "owner" => "ann", "secret" => 7 })
      [app, ann].each do |allowed|
        assert_equal 7, allowed.get("#{order}.secret")
        assert_equal true, allowed.set("#{order}.note", "x")
        assert_equal [7], allowed.batch([["get", "#{order}.secret"]])["results"]
        assert_equal [7, true], allowed.pipeline([["get", "#{order}.secret"], ["exists", order]])
      end
      assert_match(/not-yours/, assert_code("DENIED") { bob.get("#{order}.secret") }.detail)
      assert_code("DENIED") { bob.get("#{order}.secret", consistency: "primary") }
      assert_code("DENIED") { bob.set("#{order}.note", "y") }
      assert_code("DENIED") { bob.batch([["set", "#{order}.note", "y"]]) }
      assert_code("DENIED") { bob.call("get", order, nil, { "identity" => "ann" }) }
      assert_equal "x", bob.get("#{order}.note")
    end
    assert_code("DENIED") { bob.pipeline(Array.new(8) { |i| ["set", "orders.o#{i}.note", "y"] }) }
    assert_equal ["x"] * 8, app.pipeline(Array.new(8) { |i| ["get", "orders.o#{i}.note"] })
    assert_code("REFUSED") { app.set("orders.o1.state", "sent") }
    assert_code("NOPERM") { ann.flush }
    assert_code("NOPERM") { ann.plugin_list }
  end

  def check_methods(app)
    4.times do |i|
      assert_equal 1, app.call_method("probe.p#{i}.incr")
      assert_equal 2, app.call_method("probe.p#{i}.incr", consistency: "replicated")
      assert_equal 2, app.get("probe.p#{i}.number")
      assert_equal({ "a" => 1 }, app.call_method("probe.p#{i}.echo", { a: 1 }))
      assert_nil app.call_method("probe.p#{i}.who")
      [{ "user" => 17 }, false, Tremula::Bytes.new("\x00")].each do |identity|
        answer = app.with_identity(identity).call_method("probe.p#{i}.who")
        assert_equal Tremula::CBOR.encode(identity), Tremula::CBOR.encode(answer)
      end
    end
    assert_match(/no-method/, assert_code("REFUSED") { app.call_method("probe.p1.fly") }.detail)
  end

  def check_plugins(app)
    gate = app.plugin_put(File.binread(GATEKEEPER))
    settings = app.plugin_put("name")
    app.set("users.u1", { "x" => 1 })

    app.plugin_attach("users.*", "names", gate, settings, report: true)
    app.set("users.u2", { "x" => 1 })
    checked = app.gate_check("users", examples: 1)
    assert_equal [2, 2, 1], [checked["checked"], checked["refused"], checked["problems"].size]
    assert_equal 1, app.gate_check("users.u1")["refused"]

    assert_code("INVALIDDATA") { app.plugin_attach("users.*", "names", report: false) }
    app.plugin_attach("users.*", "names", report: false, instructions: 5_000_000, force: true)
    assert_code("REFUSED") { app.set("users.u3", { "x" => 1 }) }
    plugin = app.plugin_list["plugins"].find { |one| one["name"] == "names" }
    assert_equal ["enforce", 5_000_000, gate, settings], plugin.values_at("mode", "instructions", "component", "settings")

    app.plugin_roll_back("users.*", "names")
    assert_equal true, app.set("users.u3", { "x" => 1 })
    assert_code("INVALIDDATA") { app.plugin_roll_back("users.*", "names") }
    app.plugin_roll_back("users.*", "names", force: true)
    assert_code("REFUSED") { app.set("users.u4", { "x" => 1 }) }

    assert_equal true, app.plugin_detach("users.*", "names")["changed"]
    assert_equal true, app.set("users.u4", { "x" => 1 })
    assert_code("BADPLUGIN") { app.plugin_roll_back("users.*", "names") }
    # The gatekeeper is also attached elsewhere.
    assert_equal [settings], app.plugin_prune
    assert_equal [], app.plugin_prune
  end

  def check_subscriptions(app)
    bob = app.with_identity("bob")
    app.set("items.open", { "public" => true, "n" => 0 })
    app.set("items.closed", { "public" => false, "n" => 0 })
    assert_code("DENIED") { bob.watch("items.closed") }
    assert_code("DENIED") { bob.live_query("items.closed.n") }

    seen = bob.watch("items")
    query = bob.live_query("items.open.n")
    assert_equal 0, query.receive(timeout: 5)["value"]
    app.set("items.closed.n", 1)
    app.set("items.open.n", 2)
    assert_equal "items.open.n", seen.receive(timeout: 5)["path"]
    assert_equal 2, query.receive(timeout: 5)["value"]
    assert_equal true, bob.unsubscribe(seen)

    assert_equal 2, bob.get(bob.prepare_path("items.open.n"))
    assert_code("DENIED") { bob.get(bob.prepare_path("items.closed.n")) }
    bob.send_no_reply("set", "orders.quiet", { "state" => "new", "owner" => "ann" })
    wait_until { app.exists?("orders.quiet") }
    bob.send_no_reply("set", "orders.quiet.note", "y")
    app.with_identity("ann").send_no_reply("set", "orders.quiet.done", true)
    wait_until { app.exists?("orders.quiet.done") }
    assert_equal false, app.exists?("orders.quiet.note")
  end

  def test_a_client_of_a_single_node
    with_nodes(1) do |ports|
      Tremula::Client.open(host: "127.0.0.1", port: ports[0]) do |app|
        check_access(app)
        check_methods(app)
        check_plugins(app)
        check_subscriptions(app)
      end
    end
  end

  def test_a_cluster_client_and_a_client_of_one_of_the_nodes
    with_nodes(3) do |ports|
      Tremula::ClusterClient.open(seeds: ports.map { |port| ["127.0.0.1", port] }, write_timeout: 15.0) do |app|
        check_access(app)
        check_methods(app)
        check_plugins(app)
      end
      Tremula::Client.open(host: "127.0.0.1", port: ports[1]) { |app| check_subscriptions(app) }
    end
  end
end
