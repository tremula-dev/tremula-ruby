# frozen_string_literal: true

require_relative "cbor"
require_relative "commands"
require_relative "connection_commands"
require_relative "frame"
require_relative "mapper"

module Tremula
  # Somebody who uses the application, so that a client can do something on their behalf.
  class Identity
    # The name of the option.
    OPTION = "identity"

    # Raises without an identity, which would make this the application itself.
    def initialize(value)
      # A copy, so that nobody can change who this is afterwards.
      @value = CBOR.decode(CBOR.encode(Mapper.to_value(value)))
      return unless @value.nil?

      raise ArgumentError, "An identity can't be nil. Without one, a request is from the application itself"
    end

    # The same request on behalf of this user, whatever identity it had.
    def on(request)
      # The key can also be a symbol.
      opts = (request.opts || {}).reject { |key, _| key.to_s == OPTION }
      opts[OPTION] = @value
      request.with_opts(opts)
    end
  end
  private_constant :Identity

  # What the views of both clients have in common.
  module Identified
    # Without a token, unlike `Commands#hello`: the connection is that of the application. For the same reason,
    # the views don't have `auth`.
    def hello
      call("hello")
    end
  end
  private_constant :Identified

  # What `Client#with_identity` returns: the same connection, but all requests have the identity. It isn't a
  # `Client`, so that nothing can be used by mistake that wouldn't add that.
  class IdentifiedClient
    include Commands
    include ConnectionCommands
    include Identified

    undef_method :auth

    # :nodoc:
    def initialize(client, identity)
      @client = client
      @identity = Identity.new(identity)
    end

    # See `Client#call`.
    def call(op_or_request, path = nil, value = nil, opts = nil, params: nil, forwarded: false, timeout: nil)
      request = @identity.on(Request.build(op_or_request, path, value, opts, params: params))
      @client.call(request, forwarded: forwarded, timeout: timeout)
    end

    # See `Client#send_no_reply`.
    def send_no_reply(op, path = nil, value = nil, opts = nil)
      @client.send_no_reply(@identity.on(Request.build(op, path, value, opts)))
    end

    # See `Client#pipeline`.
    def pipeline(requests)
      @client.pipeline(requests.map { |request| @identity.on(Request.coerce(request)) })
    end

    # See `Client#subscribe`.
    def subscribe(request, buffer_size: 64, forwarded: false)
      @client.subscribe(@identity.on(Request.coerce(request)), buffer_size: buffer_size, forwarded: forwarded)
    end

    # See `Client#unsubscribe`.
    def unsubscribe(sub)
      @client.unsubscribe(sub)
    end
  end

  # What `ClusterClient#with_identity` returns.
  class IdentifiedClusterClient
    include Commands
    include Identified

    undef_method :auth

    # :nodoc:
    def initialize(client, identity)
      @client = client
      @identity = Identity.new(identity)
    end

    # See `ClusterClient#call`.
    def call(op_or_request, path = nil, value = nil, opts = nil, params: nil)
      @client.call(@identity.on(Request.build(op_or_request, path, value, opts, params: params)))
    end

    # See `ClusterClient#pipeline`.
    def pipeline(requests)
      @client.pipeline(requests.map { |request| @identity.on(Request.coerce(request)) })
    end
  end
end
