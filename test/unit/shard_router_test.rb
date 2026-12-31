# frozen_string_literal: true

require "test_helper"

class ShardRouterTest < Minitest::Test
  def setup
    @router = Tremula::ShardRouter.new(
      slot_count: 256,
      default_depth: 1,
      rules: { "sessions" => 2 }
    )
  end

  # --- All 4 Official FNV-1a Slot Routing Test Vectors ---

  def test_official_routing_vectors
    r1 = @router.route("counter")
    assert r1.single_shard?
    assert_equal 99, r1.slot
    assert_equal "counter", r1.owner_key

    r2 = @router.route("users.42.name")
    assert r2.single_shard?
    assert_equal 51, r2.slot
    assert_equal "users", r2.owner_key

    r3 = @router.route("sessions.s1.user")
    assert r3.single_shard?
    assert_equal 140, r3.slot
    assert_equal "sessions.s1", r3.owner_key

    r4 = @router.route("sessions.s2")
    assert r4.single_shard?
    assert_equal 165, r4.slot
    assert_equal "sessions.s2", r4.owner_key
  end

  def test_scatter_and_complex_paths
    refute @router.route(".").single_shard?
    refute @router.route("").single_shard?
    refute @router.route(nil).single_shard?
    refute @router.route("sessions").single_shard?
    refute @router.route("sessions.*").single_shard?
    refute @router.route("sessions..user").single_shard?
    refute @router.route("*").single_shard?

    # Pathological filter / bracket expressions preserve leading keys
    assert_equal @router.route("sessions.s1").slot, @router.route("sessions.s1.cart[?(@.qty > 1)].sku").slot
    assert_equal @router.route("users").slot, @router.route("users[0].name").slot
    assert_equal @router.route("users").slot, @router.route("users..email").slot
  end

  def test_longest_prefix_rule_wins
    router = Tremula::ShardRouter.new(
      slot_count: 256,
      default_depth: 1,
      rules: {
        "tenants" => 2,
        "tenants.sessions" => 3
      }
    )

    assert_equal "tenants.acme", router.route("tenants.acme.config").owner_key
    refute router.route("tenants.sessions").single_shard?
    assert_equal "tenants.sessions.s1", router.route("tenants.sessions.s1.cart").owner_key
  end

  def test_invalid_rules
    assert_raises(Tremula::InvalidPathError) { @router.set_depth("bad..prefix", 2) }
    assert_raises(Tremula::ClientError) { @router.set_depth("a.b", 1) }
    assert_raises(Tremula::ClientError) { @router.set_depth("a", 0) }
  end
end
