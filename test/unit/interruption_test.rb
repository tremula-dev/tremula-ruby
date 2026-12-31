# frozen_string_literal: true

require "test_helper"
require "timeout"
require "fake_server"

class InterruptionTest < Minitest::Test
  Interruption = Class.new(StandardError)

  def setup
    @here, @there = UNIXSocket.pair
    @client = Tremula::Client.new(socket: @here)
  end

  def teardown
    @client.close
    @there.close
  end

  def read
    frame = Tremula::Frame.read(@there)
    [frame.id, Tremula::CBOR.decode(frame.payload)]
  end

  def reply(id, value, type: Tremula::Frame::TYPE_RESPONSE)
    @there.write(Tremula::Frame.encode(type, id, Tremula::CBOR.encode(value)))
  end

  # Runs the block in a thread, and interrupts that once the server has the request.
  def interrupt(error, &block)
    thread = Thread.new(&block)
    thread.report_on_exception = false
    seen = read
    wait_for { thread.stop? }
    thread.raise(error)
    assert_raises(error) { thread.join }
    seen
  end

  def wait_for
    Timeout.timeout(5) { sleep 0.001 until yield }
  end

  def test_an_id_is_not_used_again_before_its_late_reply
    [Interruption, Class.new(Exception)].each do |error|
      id, = interrupt(error) { @client.get("old") }
      @client.instance_variable_set(:@next_id, id)
      result = Thread.new { @client.get("new") }
      other, = read
      refute_equal id, other
      reply(id, "old")
      reply(other, "new")
      assert_equal "new", result.value

      # Now it is free.
      wait_for { @client.instance_variable_get(:@pending).empty? }
    end
  end

  def test_a_subscription_that_was_interrupted_is_ended
    id, = interrupt(Interruption) { @client.watch("a") }
    reply(id, { "path" => "a" })
    reply(id, { "event" => "change" }, type: Tremula::Frame::TYPE_PUSH)
    other, request = read
    assert_equal ["unsubscribe", nil, id], request
    refute_equal id, other
    assert_includes @client.instance_variable_get(:@subscriptions), id
    reply(other, true)
    wait_for { @client.instance_variable_get(:@subscriptions).empty? }
    refute_predicate @client, :closed?
  end

  def test_nothing_follows_a_part_of_a_frame
    # Nobody reads, so this gets stuck.
    thread = Thread.new { @client.set("a", "x" * 5_000_000) }
    thread.report_on_exception = false
    wait_for { @there.wait_readable(0) && thread.stop? }
    thread.raise(Interruption)
    assert_raises(Interruption) { thread.join }
    assert_predicate @client, :closed?
    assert_raises(Tremula::NotSentError) { @client.get("a") }
  end

  def test_what_cannot_be_encoded_leaves_nothing_behind
    assert_raises(Tremula::ProtocolError) { @client.set("a", { 1 => 2 }) }
    assert_raises(Tremula::ProtocolError) { @client.subscribe(Tremula::Request.new("watch", Object.new)) }
    assert_empty @client.instance_variable_get(:@pending)
    assert_empty @client.instance_variable_get(:@subscriptions)
    refute_predicate @client, :closed?
  end

  def test_a_pipeline_that_was_partly_sent_does_not_say_otherwise
    outcomes = [true, Tremula::NotSentError.new("closed")]
    @client.define_singleton_method(:pipeline_outcomes) { |_| outcomes }
    assert_raises(IOError) { @client.pipeline([]) }
    outcomes.shift
    assert_raises(Tremula::NotSentError) { @client.pipeline([]) }
  end

  def test_a_cluster_client_does_not_say_that_nothing_was_sent_after_an_attempt
    ways = [->(c) { c.get("a") }, ->(c) { c.set("a", 1) }, ->(c) { c.pipeline([["set", "a", 1], ["get", "b"]]) }]
    ways.each do |way|
      client = server = nil
      server = FakeServer.new do |request|
        next FakeServer.topology([server]) if request.op == "cluster.topology"

        # The next attempt finds it closed.
        peers = client.instance_variable_get(:@peers)
        unless peers.singleton_methods.include?(:get)
          peers.define_singleton_method(:get) { |_| raise Tremula::NotSentError, "gone" }
        end
        Thread.new { sleep 0.3; client.close }
        Tremula::ClientError.new("TRYAGAIN", "soon")
      end
      client = Tremula::ClusterClient.new(seeds: [["127.0.0.1", server.port]])
      assert_raises(IOError) { way.call(client) }
    ensure
      client&.close
      server&.close
    end
  end
end
