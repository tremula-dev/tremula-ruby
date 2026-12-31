# frozen_string_literal: true

require "test_helper"
require "fake_server"

class IdentityTest < Minitest::Test
  ADA = { "user" => 17, "roles" => ["a"], "none" => {} }.freeze

  Person = Data.define(:id)

  # For parameters that can't be a text.
  ARGUMENTS = {
    ops: [["get", "a"]], entries: [["a", 1]], member_or_entries: [["a", 1]], values: [1], members: [1], sources: ["b"],
    delta: 2, depth: 2, offset: 1, value: 1, ttl_ms: 5, bucket_ms: 5, fence: 1, as: Hash, model_class: Hash
  }.freeze

  def teardown
    @client&.close
    @servers&.each(&:close)
  end

  def standalone(&answer)
    @servers = [FakeServer.new(&answer)]
    @client = Tremula::Client.new(host: "127.0.0.1", port: @servers[0].port)
  end

  def cluster(size = 2, &answer)
    @servers = Array.new(size) do
      FakeServer.new do |request|
        next FakeServer.topology(@servers) if request.op == "cluster.topology"

        answer ? answer.call(request) : FakeServer::ANSWER
      end
    end
    @client = Tremula::ClusterClient.new(seeds: @servers.map { |server| ["127.0.0.1", server.port] })
  end

  # All requests except those that the cluster client makes for itself.
  def seen
    @servers.flat_map(&:drain).reject { |request| request.op == "cluster.topology" && request.opts.nil? }
  end

  def invoke(target, name)
    positional = []
    named = {}
    target.method(name).parameters.each do |kind, parameter|
      value = ARGUMENTS.fetch(parameter, "a")
      positional << value if kind == :req
      named[parameter] = value if kind == :keyreq
    end
    target.public_send(name, *positional, **named)
  rescue NoMethodError, TypeError, ArgumentError, Tremula::Error => e
    # The fake answer doesn't suit all of them.
    raise if e.is_a?(ArgumentError) && e.message.include?("wrong number")
  end

  def assert_everything_identified(view, modules)
    names = modules.flat_map { |mod| mod.public_instance_methods(false) } - [:auth]
    assert_operator names.size, :>, 90
    names.each do |name|
      invoke(view, name)
      requests = seen
      refute_empty requests, "#{name} hasn't sent anything"
      requests.each do |request|
        assert_equal ADA, request.opts&.fetch("identity", nil), "#{name} has lost the identity"
        assert_equal [["get", "a"]], request.value if name == :batch
      end
    end
  end

  def test_all_operations_of_a_connection_have_the_identity
    standalone
    assert_everything_identified(@client.with_identity(ADA), [Tremula::Commands, Tremula::ConnectionCommands])
  end

  def test_all_operations_of_a_cluster_client_have_the_identity
    cluster
    assert_everything_identified(@client.with_identity(ADA), [Tremula::Commands])
  end

  def test_other_ways_of_sending
    standalone
    view = @client.with_identity(ADA)
    view.call("get", "a.$0", nil, { "consistency" => "primary" }, params: ["b"])
    assert_equal({ "consistency" => "primary", "params" => ["b"], "identity" => ADA }, @servers[0].take.opts)
    view.call(Tremula::Request.new("get", "a"), timeout: 5)
    view.pipeline([["exists", "a"], Tremula::Request.new("set", "b", 1, { "nx" => true })])
    view.subscribe(["watch", "a"])
    view.send_no_reply("incr", "a")
    view.send_no_reply(Tremula::Request.new("incr", "a"))
    requests = Array.new(6) { @servers[0].take }
    assert_equal %w[get exists set watch incr incr], requests.map(&:op)
    requests.each { |request| assert_equal ADA, request.opts["identity"] }
    assert_equal true, requests[2].opts["nx"]
  end

  def test_the_view_wins
    standalone
    view = @client.with_identity("ada")
    [{ "identity" => "bob" }, { identity: "bob" }, { "identity" => nil }, { "identity" => "bob", identity: "eve" }].each do |opts|
      request = Tremula::Request.new("get", "a", nil, opts)
      view.call("get", "a", nil, opts)
      view.call(request)
      view.pipeline([request])
      view.send_no_reply("get", "a", nil, opts)
      view.subscribe(request)
      5.times { assert_equal({ "identity" => "ada" }, @servers[0].take.opts) }
      assert_equal opts, request.opts
    end
  end

  def test_there_has_to_be_an_identity
    standalone
    nothing = Object.new
    def nothing.to_tremula_value = nil
    [nil, nothing].each do |identity|
      error = assert_raises(ArgumentError) { @client.with_identity(identity) }
      assert_match(/can't be nil/, error.message)
    end
    assert_raises(Tremula::ProtocolError) { @client.with_identity(Object.new) }
    @client.close
    cluster
    assert_raises(ArgumentError) { @client.with_identity(nil) }
  end

  def test_it_can_be_anything_else
    standalone
    { false => false, 0 => 0, "" => "", [] => [], {} => {}, Tremula::Bytes.new("\xff") => "\xff".b, { id: 1 } => { "id" => 1 }, Person.new(id: 1) => { "id" => 1 } }.each do |identity, sent|
      @client.with_identity(identity).get("a")
      assert_equal sent, @servers[0].take.opts["identity"]
    end
  end

  def test_it_does_not_change_afterwards
    standalone
    user = { "roles" => ["reader"] }
    view = @client.with_identity(user)
    user["roles"] << "admin"
    view.get("a")
    assert_equal({ "roles" => ["reader"] }, @servers[0].take.opts["identity"])
  end

  def test_the_client_and_other_views_are_unaffected
    standalone { |request| request.opts&.fetch("identity", nil) }
    views = { nil => @client, "ada" => @client.with_identity("ada"), "bob" => @client.with_identity("bob") }
    views.map do |identity, view|
      Thread.new { 200.times { assert_equal [identity], [view.get("a")] } }
    end.each(&:join)
    @client.set("a", 1)
    assert_nil @servers[0].drain.last.opts
  end

  def test_what_a_view_does_not_have
    standalone
    connection = @client.with_identity("ada")
    @client.close
    cluster
    [connection, @client.with_identity("ada")].each do |view|
      %i[auth close with_identity].each { |name| refute_respond_to view, name }
      assert_raises(ArgumentError) { view.hello(token: "t") }
    end
    %i[watch subscribe send_no_reply prepare_path].each { |name| refute_respond_to @client.with_identity("ada"), name }
  end

  def test_a_cluster_client_keeps_it_in_all_attempts_and_groups
    failures = [Tremula::ClientError.new("TRYAGAIN", "soon"), :hang_up]
    cluster { |request| request.op == "cluster.topology" ? nil : (failures.shift || true) }
    view = @client.with_identity(ADA)
    view.set("a", 1)
    requests = seen
    assert_equal 3, requests.size
    assert_equal 1, requests.map { |request| request.opts["write_id"] }.uniq.size
    assert(requests.all? { |request| request.opts["identity"] == ADA })

    failures.push(Tremula::ClientError.new("TRYAGAIN", "soon"), :hang_up)
    view.get("a")
    assert_equal([ADA] * 3, seen.map { |request| request.opts["identity"] })

    failures.push(:hang_up)
    view.pipeline(Array.new(20) { |i| [i.even? ? "set" : "exists", "k#{i}", i.even? ? 1 : nil] })
    groups = @servers.map(&:drain).each { |group| group.reject! { |request| request.op == "cluster.topology" } }
    groups.each { |group| refute_empty group }
    assert(groups.flatten.all? { |request| request.opts["identity"] == ADA })
  end
end
