# frozen_string_literal: true

require "test_helper"
require "fake_server"

class CloseTest < Minitest::Test
  def setup
    @connections = Queue.new
    @asked = Queue.new
    @release = Queue.new
    @server = FakeServer.new do |request|
      next FakeServer.topology([@server]) if request.op == "cluster.topology"

      @asked << true
      @release.pop
      true
    end
    @client = Tremula::ClusterClient.new(seeds: [["127.0.0.1", @server.port]])
    # Counts what is opened from now on.
    connections = @connections
    @client.instance_variable_get(:@peers).define_singleton_method(:connect) do |node|
      connections << node
      super(node)
    end
  end

  def teardown
    @client.close
    @release.close
    @server.close
  end

  def ways
    [
      -> { @client.get("a") }, -> { @client.set("a", 1) }, -> { @client.pipeline([["get", "a"]]) },
      -> { @client.with_identity("ada").get("a") }, -> { @client.plugin_roll_back("a.*", "a") }
    ]
  end

  def test_a_closed_cluster_client_does_not_connect_again
    @client.close
    [*ways, -> { @client.refresh! }].each do |way|
      assert_equal "Client is closed", assert_raises(Tremula::NotSentError, &way).message
    end
    assert_empty @connections
  end

  def test_requests_that_are_going_on_do_not_connect_again
    # The connection is there already.
    warm = Thread.new { @client.get("a") }
    @asked.pop
    @release << true
    warm.join
    @connections.clear

    threads = ways.map { |way| Thread.new { assert_raises(IOError, Tremula::NotSentError, &way) } }
    # The server answers one at a time.
    @asked.pop
    sleep 0.05
    @client.close
    threads.each { |thread| assert thread.join(5), "Still going on" }
    assert_empty @connections
  end
end
