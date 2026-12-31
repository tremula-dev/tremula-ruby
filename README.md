# tremula-ruby

Official Ruby client for [Tremula](https://github.com/Qard/tremula) — zero runtime dependencies, Ruby 3.2+ stdlib only.

## Features

- **Multiplexed binary CBOR protocol (`Tremula::Client`)** — single connection supports concurrent requests, coalesced pipelines, fire-and-forget `NO_REPLY` calls, prepared path handles (`"PH"`), and live push subscriptions (`watch`, `stream_follow`, `live_query`).
- **Topology-aware cluster client (`Tremula::ClusterClient`)** — automatic `cluster.topology` discovery, 64-bit FNV-1a slot routing with configurable shard depth rules, 1500 ms read-your-writes stickiness, multi-slot concurrent pipelines, and idempotent per-slot `write_id` retries across node failovers.
- **Transport flexibility** — TCP (`TCP_NODELAY`), TLS (with optional custom CA and SNI `tls_name`), and Unix domain sockets.
- **Zero runtime dependencies** — self-contained restricted RFC 8949 CBOR encoder/decoder and wire framing built entirely on Ruby stdlib.

## Installation

Add to your `Gemfile`:

```ruby
gem "tremula"
```

Or install directly:

```bash
gem install tremula
```

## Standalone Usage

```ruby
require "tremula"

Tremula::Client.open(host: "127.0.0.1", port: 7420, token: nil) do |client|
  client.ping # => "pong"

  # Tree operations & filter queries
  client.set("users.42", { "name" => "Ada", "score" => 100 }, ttl_s: 60)
  client.get("users.42.name") # => "Ada"
  client.incr("users.42.score", 5) # => 105

  # Prepared path handles
  handle = client.prepare_path("users.42.name")
  client.get(handle) # => "Ada"

  # Pipelining
  results = client.pipeline([
    ["set", "a", 1],
    ["incr", "a", 2],
    ["get", "a"]
  ])
  # => [true, 3, 3]

  # Live subscriptions
  sub = client.watch("users")
  client.set("users.99", { "name" => "Grace" })
  event = sub.receive(timeout: 2.0)
  client.unsubscribe(sub)
end
```

## Cluster Usage

```ruby
require "tremula"

Tremula::ClusterClient.open(
  seeds: [["127.0.0.1", 7420], ["127.0.0.1", 7421], ["127.0.0.1", 7422]],
  token: nil,
  write_timeout: 10.0
) do |cluster|
  # Routes directly to the slot primary and attaches an idempotent write_id
  cluster.set("sessions.s1.user", "alice", consistency: "durable")

  # Read-your-writes routes to primary for 1500 ms after a write to the same slot
  cluster.get("sessions.s1.user") # => "alice"

  # Multi-slot pipeline fans out concurrently across owning nodes
  cluster.pipeline([
    ["set", "sessions.s1.n", 1],
    ["set", "sessions.s2.n", 2],
    ["get", "sessions.s1.n"],
    ["get", "sessions.s2.n"]
  ])
end
```

## Object Mapping (`Tremula::Model`, `Data.define`, `Struct`)

Both `Tremula::Client` and `Tremula::ClusterClient` automatically convert `Tremula::Model`, Ruby 3.2+ `Data.define`, and `Struct` objects in `set`/`merge`, and map results back via `get(..., as:)` or `get_as(...)`:

```ruby
class CartItem
  include Tremula::Model
  attribute :sku, String
  attribute :qty, Integer, default: 1
end

class Session
  include Tremula::Model
  attribute :user_name, String, as: "name"
  attribute :views, Integer, default: 0
  attribute :active, :boolean, default: true
  attribute :tags, Set, of: String
  attribute :cart, Array, of: CartItem
  attribute :created_at, Time, optional: true
end

session = Session.new(
  user_name: "Ada",
  tags: Set["ruby", "vip"],
  cart: [CartItem.new(sku: "BOOK-1", qty: 2)]
)

client.set("sessions.s1", session)
client.incr("sessions.s1.views") # surgical sub-field mutation

loaded = client.get("sessions.s1", as: Session)
loaded.views      # => 1
loaded.cart.first # => #<CartItem sku="BOOK-1" qty=2>

# Works with Ruby Data.define and Struct too
Profile = Data.define(:name, :role)
client.set("profiles.ada", Profile.new(name: "Ada", role: "admin"))
client.get_as("profiles.ada", Profile) # => #<data Profile name="Ada", role="admin">
```

## Development & Testing

```bash
# Run unit tests (CBOR, framing, all 14 wire vectors, FNV-1a routing, write_id tracking)
bundle exec rake unit

# Run full test suite including live standalone & 3-node cluster integration tests
TREMULA_BIN=/path/to/tremula bundle exec rake test
```

## License

MIT License. Copyright (c) 2026 Stephen Belanger.
