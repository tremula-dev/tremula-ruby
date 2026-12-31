# frozen_string_literal: true

require_relative "frame"

module Tremula
  # What a single connection can do besides `Commands`: prepared paths and subscriptions.
  #
  # Including classes must implement `call` and `subscribe`.
  module ConnectionCommands
    # Prepares a path template on this connection and returns its 6-byte `"PH"` handle.
    def prepare_path(path)
      call("path.prepare", path)
    end

    # --- Live Push Subscriptions ---

    def watch(path = ".", buffer_size: 64)
      subscribe(Request.new("watch", path), buffer_size: buffer_size)
    end

    def stream_follow(path, after: "$", buffer_size: 64)
      subscribe(Request.new("stream.follow", path, nil, { "after" => after }), buffer_size: buffer_size)
    end

    def live_query(query_path, buffer_size: 64)
      subscribe(Request.new("live_query", query_path), buffer_size: buffer_size)
    end
  end
end
