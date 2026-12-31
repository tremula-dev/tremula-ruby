# frozen_string_literal: true

require "test_helper"
require "fake_server"

class CommandsTest < Minitest::Test
  def test_flush_and_get_with_an_exception
    server = FakeServer.new { |request| request.path == "b" ? { "x" => 1 } : nil }
    Tremula::Client.open(host: "127.0.0.1", port: server.port) do |client|
      client.flush
      client.flush(consistency: "replicated")
      assert_equal ["flush"], server.take.to_a
      assert_equal ["flush", nil, nil, { "consistency" => "replicated" }], server.take.to_a
      assert_equal({ "x" => 1 }, client.get!("b", as: Hash))
      error = assert_raises(Tremula::Error) { client.get!("a", as: Hash) }
      assert_equal 'Path not found: "a"', error.message
    end
  ensure
    server&.close
  end
end
