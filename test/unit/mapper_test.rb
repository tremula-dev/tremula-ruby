# frozen_string_literal: true

require "test_helper"

class MapperTest < Minitest::Test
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

  class AdminSession < Session
    attribute :role, String, default: "admin"
  end

  class BlobEnvelope
    include Tremula::Model

    attribute :id, String
    attribute :payload, Tremula::Bytes
    attribute :scores, Hash, of: Float
    attribute :note, String, default: nil
    attribute :token, String, default: -> { "generated" }
  end

  class NestedOwner
    include Tremula::Model

    Point = Data.define(:x, :y)

    attribute :label, String
    attribute :primary_item, CartItem
    attribute :origin, Point, optional: true
  end

  UserData = Data.define(:name, :role, :views)
  EmptyData = Data.define
  PositionalStruct = Struct.new(:host, :port)
  KeywordStruct = Struct.new(:host, :port, keyword_init: true)
  ExplicitPositionalStruct = Struct.new(:host, :port, keyword_init: false)

  class FakeClient
    include Tremula::Commands

    attr_reader :calls
    attr_accessor :next_result

    def initialize
      @calls = []
      @next_result = nil
    end

    def call(op, path = nil, value = nil, opts = nil, params: nil)
      @calls << { op: op, path: path, value: value, opts: opts, params: params }
      @next_result
    end
  end

  def test_model_defaults_accessors_and_mutable_isolation
    s1 = Session.new(user_name: "Ada")
    s2 = Session.new(user_name: "Ada")

    assert_equal "Ada", s1.user_name
    assert_equal 0, s1.views
    assert_equal true, s1.active
    assert_equal true, s1.active?
    assert_equal Set.new, s1.tags
    assert_equal [], s1.cart
    assert_nil s1.created_at
    assert_equal s1, s2
    assert s1.eql?(s2)
    assert_equal s1.hash, s2.hash

    # Mutating collections on s1 must not affect s2
    s1.tags << "vip"
    s1.cart << CartItem.new(sku: "BOOK-1")
    assert_equal Set.new, s2.tags
    assert_equal [], s2.cart
    refute_equal s1, s2

    # Boolean false must not fall back to default true
    inactive = Session.new(user_name: "Grace", active: false)
    assert_equal false, inactive.active
    assert_equal false, inactive.active?

    # Writer accessors
    inactive.views = 42
    assert_equal 42, inactive.views
    assert_includes inactive.inspect, 'user_name="Grace"'
    assert_includes inactive.inspect, "views=42"
  end

  def test_model_to_h_and_to_tremula_value_with_renames
    ts = Time.utc(2026, 1, 2, 3, 4, 5)
    session = Session.new(
      user_name: "Ada",
      views: 3,
      active: true,
      tags: Set["ruby", "crystal"],
      cart: [CartItem.new(sku: "A1", qty: 2), CartItem.new(sku: "B2")],
      created_at: ts
    )

    # to_h uses Ruby symbol attribute names
    h = session.to_h
    assert_equal "Ada", h[:user_name]
    assert_equal 3, h[:views]
    assert_equal ts, h[:created_at]
    assert_equal 2, h[:cart].length
    assert_instance_of CartItem, h[:cart].first

    # to_tremula_value uses wire keys (including as: "name") and converts nested models
    wire = session.to_tremula_value
    expected_wire = {
      "name" => "Ada",
      "views" => 3,
      "active" => true,
      "tags" => Set["ruby", "crystal"],
      "cart" => [
        { "sku" => "A1", "qty" => 2 },
        { "sku" => "B2", "qty" => 1 }
      ],
      "created_at" => ts
    }
    assert_equal expected_wire, wire

    # Optional nil fields are omitted on wire
    minimal = Session.new(user_name: "Bob")
    refute minimal.to_tremula_value.key?("created_at")

    # Full CBOR round-trip
    decoded_wire = Tremula::CBOR.decode(Tremula::CBOR.encode(wire))
    restored = Session.from_tremula_value(decoded_wire)
    assert_equal session, restored
    assert_instance_of Set, restored.tags
    assert_instance_of CartItem, restored.cart[0]
    assert_equal "A1", restored.cart[0].sku
    assert_equal 2, restored.cart[0].qty
    assert_equal ts, restored.created_at
  end

  def test_model_from_tremula_value_defaults_extra_keys_and_coercions
    # Missing defaulted/collection/optional fields + extra unknown wire fields
    raw = {
      "name" => "Linus",
      "tags" => %w[kernel git], # Array coerced to Set
      "cart" => [{ "sku" => "K1" }], # missing qty uses default 1
      "created_at" => nil,
      "unknown_future_field" => { "ignored" => true }
    }
    session = Session.from_tremula_value(raw)
    assert_equal "Linus", session.user_name
    assert_equal 0, session.views
    assert_equal true, session.active
    assert_equal Set["kernel", "git"], session.tags
    assert_equal [CartItem.new(sku: "K1", qty: 1)], session.cart
    assert_nil session.created_at

    # Symbol wire keys also work
    from_sym = Session.from_tremula_value(name: "Matz", views: 9)
    assert_equal "Matz", from_sym.user_name
    assert_equal 9, from_sym.views

    # nil maps to nil; existing instance returns itself
    assert_nil Session.from_tremula_value(nil)
    assert_same session, Session.from_tremula_value(session)
  end

  def test_model_inheritance
    admin = AdminSession.new(user_name: "Root", views: 5)
    assert_equal "Root", admin.user_name
    assert_equal 5, admin.views
    assert_equal "admin", admin.role
    refute Session.tremula_attributes.key?(:role)

    wire = admin.to_tremula_value
    assert_equal "admin", wire["role"]
    assert_equal admin, AdminSession.from_tremula_value(wire)
  end

  def test_bytes_hash_proc_default_and_float_promotion
    raw_bytes = "\x00\x01\xfe\xff".b
    env = BlobEnvelope.new(
      id: "b1",
      payload: Tremula::Bytes.new(raw_bytes),
      scores: { "a" => 1, "b" => 2.5 }
    )
    assert_instance_of Tremula::Bytes, env.payload
    assert_equal 1.0, env.scores["a"]
    assert_instance_of Float, env.scores["a"]
    assert_nil env.note
    assert_equal "generated", env.token

    # CBOR round-trip: CBOR decodes byte string as binary String, Mapper re-wraps into Tremula::Bytes
    cbor_bytes = Tremula::CBOR.encode(Tremula::Mapper.to_value(env))
    decoded = Tremula::CBOR.decode(cbor_bytes)
    assert_equal Encoding::BINARY, decoded["payload"].encoding

    restored = Tremula::Mapper.from_value(decoded, BlobEnvelope)
    assert_instance_of Tremula::Bytes, restored.payload
    assert_equal env, restored
  end

  def test_nested_model_and_data_inside_model
    owner = NestedOwner.new(
      label: "main",
      primary_item: CartItem.new(sku: "X9", qty: 4),
      origin: NestedOwner::Point.new(x: 10, y: 20)
    )
    wire = Tremula::Mapper.to_value(owner)
    assert_equal(
      {
        "label" => "main",
        "primary_item" => { "sku" => "X9", "qty" => 4 },
        "origin" => { "x" => 10, "y" => 20 }
      },
      wire
    )

    restored = Tremula::Mapper.from_value(wire, NestedOwner)
    assert_equal owner, restored
    assert_instance_of NestedOwner::Point, restored.origin
  end

  def test_data_define_mapping_and_cbor_round_trip
    user = UserData.new(name: "Ada", role: "admin", views: 7)
    wire = Tremula::Mapper.to_value(user)
    assert_equal({ "name" => "Ada", "role" => "admin", "views" => 7 }, wire)

    decoded = Tremula::CBOR.decode(Tremula::CBOR.encode(wire))
    restored = Tremula::Mapper.from_value(decoded, UserData)
    assert_equal user, restored
    assert_instance_of UserData, restored

    # Ignores extra keys & accepts symbol keys
    with_extra = Tremula::Mapper.from_value({ "name" => "Grace", "role" => "eng", "views" => 2, "extra" => 1 }, UserData)
    assert_equal UserData.new(name: "Grace", role: "eng", views: 2), with_extra

    from_sym = Tremula::Mapper.from_value({ name: "Bob", role: "user", views: 0 }, UserData)
    assert_equal UserData.new(name: "Bob", role: "user", views: 0), from_sym

    # 0-member Data.define
    empty = EmptyData.new
    assert_equal({}, Tremula::Mapper.to_value(empty))
    assert_equal empty, Tremula::Mapper.from_value({}, EmptyData)
  end

  def test_struct_mapping_all_init_modes
    p_struct = PositionalStruct.new("127.0.0.1", 7420)
    k_struct = KeywordStruct.new(host: "127.0.0.1", port: 7420)
    e_struct = ExplicitPositionalStruct.new("127.0.0.1", 7420)

    [
      [p_struct, PositionalStruct],
      [k_struct, KeywordStruct],
      [e_struct, ExplicitPositionalStruct]
    ].each do |instance, klass|
      wire = Tremula::Mapper.to_value(instance)
      assert_equal({ "host" => "127.0.0.1", "port" => 7420 }, wire)

      decoded = Tremula::CBOR.decode(Tremula::CBOR.encode(wire))
      restored = Tremula::Mapper.from_value(decoded, klass)
      assert_equal instance, restored
      assert_instance_of klass, restored

      # Extra keys ignored, missing keys become nil
      partial = Tremula::Mapper.from_value({ "host" => "localhost", "ignored" => true }, klass)
      assert_equal "localhost", partial.host
      assert_nil partial.port
    end
  end

  def test_collection_and_time_shorthands
    items_wire = [{ "sku" => "A1", "qty" => 2 }, { "sku" => "B2" }]
    items = Tremula::Mapper.from_value(items_wire, [CartItem])
    assert_equal [CartItem.new(sku: "A1", qty: 2), CartItem.new(sku: "B2", qty: 1)], items

    assert_nil Tremula::Mapper.from_value(nil, Session)
    assert_equal Time.utc(2026, 1, 2, 3, 4, 5), Tremula::Mapper.from_value("2026-01-02T03:04:05Z", Time)
    assert_equal Time.at(1_700_000_000).utc, Tremula::Mapper.from_value(1_700_000_000, Time)
  end

  def test_validation_and_mapping_errors
    # Missing & unknown keywords on initialize
    assert_raises(ArgumentError) { CartItem.new }
    assert_raises(ArgumentError) { CartItem.new(sku: "A1", bogus: 123) }

    # Non-optional nil
    assert_raises(Tremula::MappingError) { CartItem.new(sku: nil) }
    assert_raises(Tremula::MappingError) { CartItem.from_tremula_value({ "sku" => nil }) }

    # Missing required wire attribute
    assert_raises(Tremula::MappingError) { Session.from_tremula_value({ "views" => 1 }) }

    # Wrong types
    assert_raises(Tremula::MappingError) { Session.from_tremula_value("not a hash") }
    assert_raises(Tremula::MappingError) { Session.from_tremula_value({ "name" => "Ada", "views" => "nope" }) }
    assert_raises(Tremula::MappingError) { Session.from_tremula_value({ "name" => "Ada", "active" => "yes" }) }
    assert_raises(Tremula::MappingError) { CartItem.from_tremula_value({ "sku" => "\x00\xff".b }) }

    # Data missing member or non-Hash
    assert_raises(Tremula::MappingError) { Tremula::Mapper.from_value({ "name" => "Ada" }, UserData) }
    assert_raises(Tremula::MappingError) { Tremula::Mapper.from_value(123, UserData) }
    assert_raises(Tremula::MappingError) { Tremula::Mapper.from_value(123, PositionalStruct) }
  end

  def test_commands_wiring_for_get_get_as_set_and_merge
    client = FakeClient.new

    session = Session.new(
      user_name: "Ada",
      views: 0,
      tags: Set["ruby"],
      cart: [CartItem.new(sku: "A1", qty: 2)]
    )

    # set converts Model automatically
    client.next_result = true
    assert_equal true, client.set("sessions.s1", session, ttl_s: 60)
    assert_equal "set", client.calls.last[:op]
    assert_equal "sessions.s1", client.calls.last[:path]
    assert_equal session.to_tremula_value, client.calls.last[:value]
    assert_equal({ "ttl_ms" => 60_000 }, client.calls.last[:opts])

    # merge converts Data / Struct automatically
    patch = UserData.new(name: "Ada L.", role: "admin", views: 10)
    client.merge("users.u1", patch)
    assert_equal "merge", client.calls.last[:op]
    assert_equal({ "name" => "Ada L.", "role" => "admin", "views" => 10 }, client.calls.last[:value])

    # get with as: maps hash -> Model
    client.next_result = {
      "name" => "Ada",
      "views" => 1,
      "active" => true,
      "tags" => Set["ruby"],
      "cart" => [{ "sku" => "A1", "qty" => 2 }]
    }
    got = client.get("sessions.s1", as: Session)
    assert_instance_of Session, got
    assert_equal 1, got.views
    assert_equal [CartItem.new(sku: "A1", qty: 2)], got.cart

    # get_as delegates identically
    got2 = client.get_as("sessions.s1", Session, consistency: "primary")
    assert_equal got, got2
    assert_equal({ "consistency" => "primary" }, client.calls.last[:opts])

    # Missing key returns nil even when as: is passed
    client.next_result = nil
    assert_nil client.get("sessions.missing", as: Session)
    assert_nil client.get_as("sessions.missing", UserData)
  end
end
