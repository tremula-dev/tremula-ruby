# frozen_string_literal: true

require "socket"
require "openssl"
require_relative "errors"
require_relative "cbor"
require_relative "frame"
require_relative "subscription"
require_relative "commands"
require_relative "connection_commands"
require_relative "identified_client"

module Tremula
  # Multiplexed binary CBOR client for Tremula.
  #
  # A background reader thread demultiplexes `Response`, `Error`, and `Push`
  # frames by request ID so a single connection can run concurrent requests,
  # pipelines, and live push subscriptions simultaneously.
  class Client
    include Commands
    include ConnectionCommands

    DEFAULT_PORT       = 7420
    MAX_PIPELINE_BATCH = 16_384
    WRITE_CHUNK_SIZE   = 16_384

    NotSentError = Tremula::NotSentError

    # Waiter for a contiguous range of pipelined request IDs `[base_id, base_id + count)`.
    class PipelineBatch
      attr_reader :base_id, :count, :frames, :done

      def initialize(base_id, count)
        @base_id = base_id
        @count = count
        @frames = Array.new(count)
        @remaining = count
        @done = Queue.new
      end

      def covers?(id)
        offset = id - @base_id
        offset >= 0 && offset < @count
      end

      def deliver(frame)
        @frames[frame.id - @base_id] = frame
        @remaining -= 1
        if @remaining == 0
          @done.push(true)
          true
        else
          false
        end
      end
    end
    private_constant :PipelineBatch

    # Opens a client, yields it, and ensures it is closed when the block returns.
    def self.open(**kwargs)
      client = new(**kwargs)
      return client unless block_given?

      begin
        yield client
      ensure
        client.close
      end
    end

    # Connects over a Unix domain socket.
    def self.unix(path, token: nil)
      sock = UNIXSocket.new(path)
      new(socket: sock, token: token)
    end

    def initialize(
      host: "127.0.0.1",
      port: DEFAULT_PORT,
      tls: false,
      tls_ca: nil,
      tls_name: nil,
      token: nil,
      connect_timeout: nil,
      socket: nil
    )
      @socket = socket || connect_socket(host, port, tls: tls, tls_ca: tls_ca, tls_name: tls_name, connect_timeout: connect_timeout)
      @write_mutex = Mutex.new
      @state_mutex = Mutex.new
      @next_id = 1
      @pending = {}
      @batches = []
      @subscriptions = {}
      @closed = false
      @close_reason = nil

      @reader_thread = Thread.new { reader_loop }
      @reader_thread.report_on_exception = false

      if token
        begin
          auth(token)
        rescue StandardError
          close
          raise
        end
      end
    end

    # This client on behalf of somebody who uses the application, such as `{ "user" => 17 }`. What that means is
    # up to the gates (see `guides/GATES.md` of the server). It uses the same connection.
    #
    # Raises if there is no identity: a request without one is from the application itself, which may do
    # everything that its token allows.
    #
    #   client.with_identity(session.user_id).get("orders.17")
    def with_identity(identity)
      IdentifiedClient.new(self, identity)
    end

    def close
      shut_down("Client is closed")
      if @reader_thread && @reader_thread != Thread.current
        @reader_thread.join(0.5)
      end
      nil
    end

    def closed?
      @state_mutex.synchronize { @closed }
    end

    # Sends a command request and waits for its response.
    #
    # Accepts either `call(request, forwarded: false, timeout: nil)` or
    # `call(op, path = nil, value = nil, opts = nil, params: nil, forwarded: false, timeout: nil)`.
    def call(op_or_request, path = nil, value = nil, opts = nil, params: nil, forwarded: false, timeout: nil)
      request = Request.build(op_or_request, path, value, opts, params: params)
      flags = forwarded ? Frame::FLAG_FORWARDED : Frame::FLAG_NONE
      waiter = Queue.new
      id = register(1) { |new_id| @pending[new_id] = waiter }

      write_frames(id, flags, [request]) { @state_mutex.synchronize { @pending.delete(id) } }
      # If this is interrupted, the id stays taken until the reply is there. Another request would get it otherwise.
      unwrap_frame(await_queue(waiter, timeout: timeout))
    end

    # Sends a fire-and-forget request with `NO_REPLY` flag and ID `0`.
    def send_no_reply(op, path = nil, value = nil, opts = nil)
      raise closed_error if closed?

      request = Request.build(op, path, value, opts)
      write_frames(Frame::CONNECTION_ID, Frame::FLAG_NO_REPLY, [request])
      nil
    end

    # Sends a batch of requests pipelined on this connection (coalesced write) and
    # returns their results in order.
    def pipeline(requests)
      pipeline_outcomes(requests).each_with_index do |outcome, i|
        # Those before it were sent.
        raise IOError, outcome.message if outcome.is_a?(NotSentError) && i > 0
        raise outcome if outcome.is_a?(Exception)
      end
    end

    # Like `pipeline`, but returns what has become of each request: its result, or an exception. Those that
    # certainly weren't sent have a `NotSentError`.
    # :nodoc:
    def pipeline_outcomes(requests)
      coerced = requests.map { |req| Request.coerce(req) }
      outcomes = []
      coerced.each_slice(MAX_PIPELINE_BATCH) do |slice|
        outcomes.concat(pipeline_batch(slice))
        break if outcomes.any?(Exception)
      end
      outcomes.fill(outcomes.length...coerced.length) { NotSentError.new("An earlier request of the pipeline failed") }
    end

    # --- Live Push Subscriptions ---

    def subscribe(request, buffer_size: 64, forwarded: false)
      req = Request.coerce(request)
      flags = forwarded ? Frame::FLAG_FORWARDED : Frame::FLAG_NONE
      waiter = Queue.new
      sub = nil
      id = register(1) do |new_id|
        @pending[new_id] = waiter
        sub = Subscription.new(id: new_id, path: req.path.is_a?(String) ? req.path : ".", buffer_size: buffer_size)
        @subscriptions[new_id] = sub
      end

      write_frames(id, flags, [req]) { forget_subscription(id) }
      frame = nil
      begin
        frame = await_queue(waiter)
        sub.acknowledge(unwrap_frame(frame))
      rescue ClientError, ProtocolError
        forget_subscription(id)
        raise
      ensure
        # Somebody has interrupted this, but the server has the request.
        end_later(sub, waiter) if frame.nil? && !closed?
      end
      sub
    end

    def unsubscribe(sub)
      active = @state_mutex.synchronize { @subscriptions[sub.id].equal?(sub) }
      return false unless active

      was_active = call("unsubscribe", nil, sub.id)
      @state_mutex.synchronize { @subscriptions.delete(sub.id) if @subscriptions[sub.id].equal?(sub) }
      sub.close_stream
      was_active
    end

    private

    def connect_socket(host, port, tls:, tls_ca:, tls_name:, connect_timeout:)
      tcp =
        if connect_timeout
          Socket.tcp(host, port, connect_timeout: connect_timeout)
        else
          TCPSocket.new(host, port)
        end
      tcp.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
      tcp.sync = true
      return tcp unless tls

      ctx =
        if tls.is_a?(OpenSSL::SSL::SSLContext)
          tls
        else
          c = OpenSSL::SSL::SSLContext.new
          c.set_params
          c
        end
      ctx.ca_file = tls_ca if tls_ca

      sni_host = tls_name || host
      ssl = OpenSSL::SSL::SSLSocket.new(tcp, ctx)
      ssl.hostname = sni_host
      ssl.sync_close = true
      ssl.connect
      ssl.post_connection_check(sni_host) unless ctx.verify_mode == OpenSSL::SSL::VERIFY_NONE
      ssl
    rescue StandardError
      tcp&.close rescue nil
      raise
    end

    # Returns an outcome for each request.
    def pipeline_batch(requests)
      count = requests.length
      batch = nil
      begin
        id = register(count) do |base_id|
          batch = PipelineBatch.new(base_id, count)
          @batches << batch
        end
      rescue Error => e
        return Array.new(count, e)
      end

      error = nil
      begin
        write_frames(id, Frame::FLAG_NONE, requests) { @state_mutex.synchronize { @batches.delete(batch) } }
        await_queue(batch.done)
      rescue StandardError => e
        shut_down("Pipeline was interrupted: #{e.message}")
        error = e
      end
      # Some may have been answered before the connection was lost.
      batch.frames.map { |frame| frame ? outcome_of(frame) : error }
    end

    def outcome_of(frame)
      unwrap_frame(frame)
    rescue StandardError => e
      e
    end

    def register(count)
      @state_mutex.synchronize do
        raise NotSentError, (@close_reason || "Connection closed") if @closed

        base = @next_id
        wrapped = false
        loop do
          if base + count - 1 > 0xffff
            raise Error, "No free request ids on this connection" if wrapped

            wrapped = true
            base = 1
          end
          busy = highest_id_in_use(base, count)
          break unless busy

          base = busy + 1
        end
        @next_id = base + count
        yield base
        base
      end
    end

    def highest_id_in_use(base, count)
      last = base + count - 1
      highest = nil
      if count == 1
        highest = base if @pending.key?(base) || @subscriptions.key?(base)
      else
        @pending.each_key { |used| highest = used if used >= base && used <= last && (highest.nil? || used > highest) }
        @subscriptions.each_key { |used| highest = used if used >= base && used <= last && (highest.nil? || used > highest) }
      end
      @batches.each do |batch|
        batch_last = batch.base_id + batch.count - 1
        if batch.base_id <= last && batch_last >= base
          highest = batch_last if highest.nil? || batch_last > highest
        end
      end
      highest
    end

    def forget_subscription(id)
      sub = @state_mutex.synchronize do
        @pending.delete(id)
        @subscriptions.delete(id)
      end
      sub&.close_stream
    end

    def end_later(sub, waiter)
      sub.close_stream
      Thread.new do
        unwrap_frame(await_queue(waiter))
        unsubscribe(sub)
      rescue ClientError
        forget_subscription(sub.id)
      rescue StandardError
        nil
      end
    end

    # Yields if nothing was sent. If only a part was, for example because the thread was interrupted, the
    # connection is closed, because the server would take the next request for the rest.
    def write_frames(start_id, flags, requests)
      started = false
      complete = false
      @write_mutex.synchronize do
        buf = String.new(capacity: 256, encoding: Encoding::BINARY)
        next_id = start_id
        requests.each do |req|
          buf << Frame.encode_request(req, id: next_id, flags: flags)
          if buf.bytesize >= WRITE_CHUNK_SIZE
            started = true
            write_all(buf)
            buf.clear
          end
          next_id = (next_id + 1) & 0xffff unless next_id == Frame::CONNECTION_ID
        end
        started = true
        write_all(buf) unless buf.empty?
        @socket.flush if @socket.respond_to?(:flush)
        complete = true
      rescue IOError, SystemCallError, OpenSSL::SSL::SSLError => e
        shut_down(e.message || "Write failed")
        raise
      ensure
        shut_down("Writing was interrupted") if started && !complete
      end
    ensure
      yield if block_given? && !started
    end

    def write_all(data)
      offset = 0
      total = data.bytesize
      while offset < total
        written = @socket.write(offset == 0 ? data : data.byteslice(offset, total - offset))
        raise IOError, "Socket write returned 0 bytes" if written.nil? || written == 0

        offset += written
      end
    end

    def await_queue(queue, timeout: nil)
      result = timeout.nil? ? queue.pop : queue.pop(timeout: timeout)
      if result.nil?
        if queue.closed?
          raise closed_error
        else
          shut_down("No reply within #{timeout} seconds")
          raise closed_error
        end
      end
      result
    rescue ClosedQueueError
      raise closed_error
    end

    def closed_error
      reason = @state_mutex.synchronize { @close_reason }
      IOError.new(reason || "Connection closed")
    end

    def shut_down(reason)
      @state_mutex.synchronize do
        return if @closed

        @closed = true
        @close_reason = reason
        @pending.each_value(&:close)
        @pending.clear
        @batches.each { |b| b.done.close }
        @batches.clear
        @subscriptions.each_value(&:close_stream)
        @subscriptions.clear
      end
      @socket.close rescue nil
    end

    def reader_loop
      until closed?
        frame = Frame.read(@socket)
        if frame.nil?
          shut_down("Server closed connection")
          return
        end

        if frame.response? || frame.error?
          if frame.id == Frame::CONNECTION_ID
            err = frame.error? ? frame.decode_error.message : "Unexpected id 0 response"
            shut_down("Server closed the connection: #{err}")
            return
          end
          deliver_reply(frame)
        elsif frame.push?
          deliver_push(frame)
        else
          raise ProtocolError, "Unexpected Request frame from server"
        end
      end
    rescue StandardError => e
      shut_down(e.message || "Connection closed")
    end

    def deliver_reply(frame)
      @state_mutex.synchronize do
        if (waiter = @pending.delete(frame.id))
          waiter.push(frame)
        elsif (idx = @batches.index { |b| b.covers?(frame.id) })
          @batches.delete_at(idx) if @batches[idx].deliver(frame)
        end
      end
    end

    def deliver_push(frame)
      sub = @state_mutex.synchronize do
        frame.end_of_stream? ? @subscriptions.delete(frame.id) : @subscriptions[frame.id]
      end
      return unless sub

      delivered = sub.deliver(frame.decode_payload)
      if frame.end_of_stream?
        sub.close_stream
      elsif !delivered
        Thread.new do
          unsubscribe(sub)
        rescue StandardError
          nil
        end
      end
    end

    def unwrap_frame(frame)
      raise frame.decode_error if frame.error?

      frame.decode_payload
    end
  end
end
