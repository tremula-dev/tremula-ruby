# frozen_string_literal: true

require "securerandom"
require_relative "frame"

module Tremula
  # Identifies an idempotent write as `[session, number, oldest]` so retries after
  # a lost connection or failover are never applied twice.
  WriteId = Data.define(:session, :number, :oldest) do
    def to_a
      [session, number, oldest]
    end

    def attach(request)
      opts = request.opts ? request.opts.dup : {}
      opts["write_id"] = to_a
      request.with_opts(opts)
    end
  end

  # Thread-safe per-slot sequence generator tracking monotonically increasing write
  # numbers and the oldest unanswered write number.
  class WriteIds
    attr_reader :session

    def initialize(session = SecureRandom.hex(8))
      @session = session
      @number = 0
      @unanswered = {}
      @mutex = Mutex.new
    end

    def take
      @mutex.synchronize do
        @number += 1
        @unanswered[@number] = true
        WriteId.new(session: @session, number: @number, oldest: @unanswered.each_key.first)
      end
    end

    def answered(write_id)
      num = write_id.is_a?(WriteId) ? write_id.number : write_id
      @mutex.synchronize do
        @unanswered.delete(num)
      end
    end

    def oldest_unanswered
      @mutex.synchronize { @unanswered.each_key.first }
    end
  end
end
