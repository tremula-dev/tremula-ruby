# frozen_string_literal: true

require "test_helper"
require "fake_server"

# Going back to the former version of a plugin twice undoes it, so this must not be repeated if it may have happened.
class OnceOnlyTest < Minitest::Test
  FORMER = { "pattern" => "a.*", "name" => "a", "former" => true }.freeze
  ROLL_BACK = ["plugin.attach", nil, nil, FORMER].freeze

  # The block decides about the answers. There is only one node, so that all requests are in one group.
  def with_cluster
    server = nil
    answer = proc { true }
    server = FakeServer.new { |request| request.op == "cluster.topology" ? FakeServer.topology([server]) : answer.call(request) }
    client = Tremula::ClusterClient.new(seeds: [["127.0.0.1", server.port]])
    yield client, server, ->(&block) { answer = block }
  ensure
    client&.close
    server&.close
  end

  def try_again
    Tremula::ClientError.new("TRYAGAIN", "soon")
  end

  def sent(server)
    server.drain.reject { |request| request.op == "cluster.topology" }.map(&:op)
  end

  def test_it_is_sent_once_if_that_fails
    with_cluster do |client, server, on|
      ways = [
        -> { client.plugin_roll_back("a.*", "a") },
        -> { client.with_identity("ada").plugin_roll_back("a.*", "a") },
        -> { client.call(*ROLL_BACK) },
        -> { client.call("plugin.attach", nil, nil, { pattern: "a.*", name: "a", former: true }) },
        -> { client.pipeline([ROLL_BACK]) }
      ]
      { try_again => Tremula::ClientError, :hang_up => IOError }.each do |failure, error|
        ways.each do |way|
          on.call { failure }
          assert_raises(error, &way)
          assert_equal ["plugin.attach"], sent(server)
        end
      end
    end
  end

  def test_other_changes_of_plugins_are_repeated
    with_cluster do |client, server, on|
      [{ "former" => false }, {}].each do |opts|
        failures = [try_again, :hang_up]
        on.call { failures.shift || true }
        assert_equal true, client.call("plugin.attach", nil, nil, { "pattern" => "a.*", "name" => "a" }.merge(opts))
        assert_equal 3, sent(server).size
      end
    end
  end

  def test_it_is_repeated_if_it_was_not_sent
    with_cluster do |client, server, on|
      attempts = 0
      peers = client.instance_variable_get(:@peers)
      original = peers.method(:get)
      peers.define_singleton_method(:get) do |node|
        # Not for the topology.
        if caller.any? { |line| line.include?("send_to") } && (attempts += 1).odd?
          raise Errno::ECONNREFUSED
        end

        original.call(node)
      end
      on.call { true }
      assert_equal true, client.call(*ROLL_BACK)
      assert_equal [true, true], client.pipeline([ROLL_BACK, ["get", "a"]])
      assert_equal 4, attempts
      assert_equal %w[plugin.attach plugin.attach get], sent(server)
    end
  end

  def test_a_pipeline_repeats_no_change_of_plugins
    attach = ["plugin.attach", nil, nil, FORMER.except("former")]
    requests = [attach, ROLL_BACK, ["plugin.detach", nil, nil, attach[3]], ["plugin.prune"], ["set", "a", 1]]
    with_cluster do |client, server, on|
      failures = { "plugin.attach" => [try_again], "set" => [try_again] }
      on.call { |request| failures[request.op]&.shift || true }
      error = assert_raises(Tremula::ClientError) { client.pipeline(requests) }
      assert_equal "TRYAGAIN", error.code
      assert_equal %w[plugin.attach plugin.attach plugin.detach plugin.prune set set], sent(server)

      # Nobody knows what has become of the attach.
      failures = { "plugin.attach" => [:hang_up] }
      assert_raises(IOError) { client.pipeline([attach, ["set", "a", 1]]) }
      assert_equal %w[plugin.attach set], sent(server)
    end
  end

  def test_changes_of_plugins_stay_in_order
    servers = []
    servers = Array.new(3) { FakeServer.new { |request| request.op == "cluster.topology" ? FakeServer.topology(servers) : true } }
    client = Tremula::ClusterClient.new(seeds: servers.map { |server| ["127.0.0.1", server.port] })
    10.times do
      client.pipeline([["plugin.attach", nil, nil, {}], ROLL_BACK, ["plugin.prune"]])
      assert_equal [%w[plugin.attach plugin.attach plugin.prune]], servers.map { |server| sent(server) }.reject(&:empty?)
    end
  ensure
    client&.close
    servers.each(&:close)
  end

  def test_it_is_not_repeated_because_of_others_in_a_pipeline
    with_cluster do |client, server, on|
      [[["set", "a", 1], ROLL_BACK], [ROLL_BACK, ["set", "a", 1]]].each do |requests|
        failures = [try_again]
        on.call { |request| request.op == "set" ? failures.shift || "set" : "back" }
        assert_equal requests.map { |request| request == ROLL_BACK ? "back" : "set" }, client.pipeline(requests)
        assert_equal %w[plugin.attach set set], sent(server).sort
      end
    end
  end

  def test_its_own_error_is_raised_and_others_are_still_repeated
    with_cluster do |client, server, on|
      failures = [try_again]
      on.call { |request| request.op == "set" ? failures.shift || true : try_again }
      error = assert_raises(Tremula::ClientError) { client.pipeline([["set", "a", 1], ROLL_BACK]) }
      assert_equal "TRYAGAIN", error.code
      assert_equal %w[plugin.attach set set], sent(server).sort

      on.call { |request| request.op == "set" ? true : try_again }
      assert_raises(Tremula::ClientError) { client.pipeline([["set", "a", 1], ROLL_BACK]) }
      assert_equal %w[plugin.attach set], sent(server).sort
    end
  end

  def test_an_answer_counts_even_if_the_connection_is_lost_afterwards
    with_cluster do |client, server, on|
      failures = [:hang_up]
      on.call { |request| request.op == "set" ? failures.shift || "set" : "back" }
      assert_equal %w[back set], client.pipeline([ROLL_BACK, ["set", "a", 1]])
      assert_equal %w[plugin.attach set set], sent(server)

      # Here nobody knows.
      failures = [:hang_up]
      assert_raises(IOError, SystemCallError) { client.pipeline([["set", "a", 1], ROLL_BACK]) }
      assert_equal %w[set set], sent(server)
    end
  end
end
