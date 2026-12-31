# frozen_string_literal: true

module Tremula
  # Thread-safe push subscription opened by `Client#watch`, `#stream_follow`, or `#live_query`.
  class Subscription
    include Enumerable

    attr_reader :id, :path, :ack

    def initialize(id:, path:, buffer_size: 64)
      @id = id
      @path = path
      @ack = nil
      @queue = SizedQueue.new(buffer_size)
      @lagged = false
    end

    # Blocks until the next event arrives, or returns `nil` when closed or on timeout.
    def receive(timeout: nil)
      if timeout.nil?
        @queue.pop
      else
        @queue.pop(timeout: timeout)
      end
    end

    # Iterates over events until the subscription closes.
    def each
      return enum_for(:each) unless block_given?

      while (event = receive)
        yield event
      end
    end

    def closed?
      @queue.closed?
    end

    def lagged?
      @lagged
    end

    # :nodoc:
    def acknowledge(ack)
      @ack = ack
    end

    # Non-blocking enqueue called by the background reader thread.
    # Returns `false` if the buffer was full (marking the subscription as lagged and closing it).
    # :nodoc:
    def deliver(event)
      @queue.push(event, true)
      true
    rescue ThreadError
      @lagged = true
      @queue.close
      false
    rescue ClosedQueueError
      true
    end

    # :nodoc:
    def close_stream
      @queue.close
    end
  end
end
