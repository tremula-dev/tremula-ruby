# frozen_string_literal: true

require "test_helper"
require "fake_server"

class ObjectsTest < Minitest::Test
  def setup
    @server = FakeServer.new
    @client = Tremula::Client.new(host: "127.0.0.1", port: @server.port)
  end

  def teardown
    @client.close
    @server.close
  end

  def assert_sent(*request)
    assert_equal request, @server.take.to_a
  end

  def test_call_method
    @client.call_method("sales.shoes.reserve")
    assert_sent "call", "sales.shoes.reserve"
    @client.call_method("sales.shoes.reserve", { quantity: 2 }, consistency: "replicated")
    assert_sent "call", "sales.shoes.reserve", { "quantity" => 2 }, { "consistency" => "replicated" }
  end

  def test_gate_check
    @client.gate_check
    assert_sent "gate.check", ".", nil, { "examples" => 20 }
    @client.gate_check("orders", examples: 3)
    assert_sent "gate.check", "orders", nil, { "examples" => 3 }
  end

  def test_plugins
    assert_equal "d1", @client.plugin_put("text")
    request = @server.take
    assert_equal ["plugin.put", nil, "text".b], request.to_a
    assert_equal Encoding::BINARY, request.value.encoding

    names = { "pattern" => "orders.*", "name" => "order" }
    @client.plugin_attach("orders.*", "order")
    assert_sent "plugin.attach", nil, nil, names
    @client.plugin_attach("orders.*", "order", "c", "s", report: true, instructions: 5, isolated: false, force: true)
    assert_sent "plugin.attach", nil, nil, names.merge("component" => "c", "settings" => "s", "mode" => "report", "instructions" => 5, "isolated" => false, "force" => true)
    @client.plugin_attach("orders.*", "order", report: false)
    assert_sent "plugin.attach", nil, nil, names.merge("mode" => "enforce")
    @client.plugin_roll_back("orders.*", "order")
    assert_sent "plugin.attach", nil, nil, names.merge("former" => true)
    @client.plugin_roll_back("orders.*", "order", force: true)
    assert_sent "plugin.attach", nil, nil, names.merge("former" => true, "force" => true)
    @client.plugin_detach("orders.*", "order")
    assert_sent "plugin.detach", nil, nil, names
    @client.plugin_list
    assert_sent "plugin.list"
    assert_equal ["d2"], @client.plugin_prune
    assert_sent "plugin.prune"
  end

  def test_a_cluster_client_sends_calls_to_the_primary_with_a_write_id
    servers = []
    failures = [Tremula::ClientError.new("TRYAGAIN", "soon")]
    servers = Array.new(3) do
      FakeServer.new { |request| request.op == "cluster.topology" ? FakeServer.topology(servers) : (failures.shift || true) }
    end
    cluster = Tremula::ClusterClient.new(seeds: servers.map { |server| ["127.0.0.1", server.port] })
    10.times do |i|
      path = "sales#{i}.shoes.reserve"
      cluster.call_method(path)
      requests = servers.map { |server| server.drain.select { |request| request.op == "call" } }
      primary = cluster.router.route(path).slot % 3
      assert_equal [primary], (0..2).reject { |n| requests[n].empty? }
      assert_equal i == 0 ? 2 : 1, requests[primary].size
      assert_equal 1, requests[primary].map { |request| request.opts.fetch("write_id") }.uniq.size
    end
  ensure
    cluster&.close
    servers.each(&:close)
  end

  def test_errors_have_their_code_and_message
    %w[REFUSED DENIED NOGATE GATEFAILED GATELIMIT BADPLUGIN INVALIDDATA NOTREADY SWITCHING NOSTORE LATER].each do |code|
      server = FakeServer.new { Tremula::ClientError.new(code, "because") }
      Tremula::Client.open(host: "127.0.0.1", port: server.port) do |client|
        error = assert_raises(Tremula::ClientError) { client.call_method("a.b") }
        assert_equal [code, "because", "#{code} because"], [error.code, error.detail, error.message]
      end
    ensure
      server&.close
    end
  end
end
