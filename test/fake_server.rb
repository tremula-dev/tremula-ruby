# frozen_string_literal: true

require "socket"
require "tremula"

# Answers all requests, and remembers them. The block can decide about the answer: a value, an error, or
# `:hang_up`.
class FakeServer
  # What the operations that look into their result need to find there.
  ANSWER = { "digest" => "d1", "deleted" => ["d2"] }.freeze

  attr_reader :port

  def initialize(&answer)
    @answer = answer || proc { ANSWER }
    @seen = Queue.new
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.addr[1]
    @threads = Queue.new
    @threads << Thread.new do
      loop { @threads << serve(@server.accept) }
    rescue IOError, SystemCallError
      nil
    end
  end

  def take
    @seen.pop(timeout: 5) || raise("Nothing was sent")
  end

  # What has come since the last time.
  def drain
    requests = []
    requests << @seen.pop until @seen.empty?
    requests
  end

  def close
    @server.close
    @threads.pop.kill until @threads.empty?
  end

  # The topology of a cluster of `servers`, among which the slots take turns.
  def self.topology(servers, slot_count: 8)
    ids = servers.each_index.map { |i| "n#{i}" }
    {
      "epoch" => 1, "slot_count" => slot_count, "default_depth" => 1, "rules" => {},
      "nodes" => ids.zip(servers).to_h { |id, server| [id, { "host" => "127.0.0.1", "port" => server.port }] },
      "slots" => Array.new(slot_count) { |i| { "primary" => ids[i % ids.size], "in_sync" => [ids[i % ids.size]] } }
    }
  end

  private

  def serve(socket)
    Thread.new do
      while (frame = Tremula::Frame.read(socket))
        request = Tremula::Request.coerce(Tremula::CBOR.decode(frame.payload))
        @seen << request
        answer = @answer.call(request)
        break if answer == :hang_up
        next if frame.no_reply?

        type, value = Tremula::Frame::TYPE_RESPONSE, answer
        if answer.is_a?(Tremula::ClientError)
          type, value = Tremula::Frame::TYPE_ERROR, { "code" => answer.code, "message" => answer.detail }
        end
        socket.write(Tremula::Frame.encode(type, frame.id, Tremula::CBOR.encode(value)))
      end
    rescue IOError, SystemCallError
      nil
    ensure
      socket.close
    end
  end
end
