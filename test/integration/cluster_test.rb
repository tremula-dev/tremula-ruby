# frozen_string_literal: true

require "test_helper"

class ClusterIntegrationTest < Minitest::Test
  include TremulaTestHelpers

  class ClusterCartItem
    include Tremula::Model

    attribute :sku, String
    attribute :qty, Integer, default: 1
  end

  class ClusterSession
    include Tremula::Model

    attribute :user_name, String, as: "name"
    attribute :views, Integer, default: 0
    attribute :active, :boolean, default: true
    attribute :tags, Set, of: String
    attribute :cart, Array, of: ClusterCartItem
    attribute :created_at, Time, optional: true
  end

  ClusterUserData = Data.define(:name, :tier)

  def test_three_node_cluster_routing_consistency_pipeline_and_failover
    require_tremula_bin!
    tmp_dir = Dir.mktmpdir("tremula-ruby-cluster-")
    store_dir = File.join(tmp_dir, "store")
    FileUtils.mkdir_p(store_dir)

    ports = [free_port, free_port, free_port]
    pids = []

    ports.each_with_index do |port, idx|
      pids << spawn_tremula(
        port: port,
        args: [
          "--store=file://#{store_dir}",
          "--no-journal",
          "--node-name=node#{idx + 1}",
          "--shard-depth=sessions=2",
          "--failover-timeout=60",
          "--allow-unauthenticated"
        ]
      )
    end

    seeds = ports.map { |p| ["127.0.0.1", p] }

    # Wait for all 3 nodes to join the cluster topology and assign all slots
    wait_until(timeout: 20.0) do
      Tremula::Client.open(host: "127.0.0.1", port: ports[0]) do |probe|
        topo = probe.cluster_topology
        live_nodes = topo["nodes"].values.count { |n| !n["suspended"] }
        assigned_slots = topo["slots"].count { |s| !s["primary"].nil? }
        live_nodes == 3 && assigned_slots == topo["slot_count"]
      end
    rescue StandardError
      false
    end

    Tremula::ClusterClient.open(seeds: seeds, write_timeout: 15.0) do |cluster|
      # Topology discovery & shard-depth routing
      assert_equal 3, cluster.nodes.length
      assert cluster.epoch >= 1
      assert_equal 140, cluster.router.route("sessions.s1.user").slot
      assert_equal 165, cluster.router.route("sessions.s2.user").slot

      # Durable & replicated writes + read-your-writes stickiness
      assert_equal true, cluster.set("sessions.s1.user", "alice", consistency: "durable")
      assert_equal true, cluster.set("sessions.s2.user", "bob", consistency: "replicated")
      assert_equal "alice", cluster.get("sessions.s1.user")
      assert_equal "bob", cluster.get("sessions.s2.user")
      assert_equal "alice", cluster.get("sessions.s1.user", consistency: "primary")

      # Object mapping over ClusterClient: nested Model + surgical incr + Data.define
      ts = Time.utc(2026, 4, 1, 9, 0, 0)
      mapped_session = ClusterSession.new(
        user_name: "Ada",
        views: 0,
        active: true,
        tags: Set["cluster", "ruby"],
        cart: [ClusterCartItem.new(sku: "SSD-1TB", qty: 2)],
        created_at: ts
      )
      assert_equal true, cluster.set("sessions.s3", mapped_session, consistency: "durable")
      assert_equal 1, cluster.incr("sessions.s3.views")

      loaded_session = cluster.get("sessions.s3", as: ClusterSession)
      assert_instance_of ClusterSession, loaded_session
      assert_equal "Ada", loaded_session.user_name
      assert_equal 1, loaded_session.views
      assert_equal true, loaded_session.active
      assert_equal Set["cluster", "ruby"], loaded_session.tags
      assert_equal [ClusterCartItem.new(sku: "SSD-1TB", qty: 2)], loaded_session.cart
      assert_equal ts, loaded_session.created_at
      assert_equal loaded_session, cluster.get_as("sessions.s3", ClusterSession)
      assert_nil cluster.get("sessions.missing", as: ClusterSession)

      user_data = ClusterUserData.new(name: "Grace", tier: "enterprise")
      assert_equal true, cluster.set("users.grace", user_data, consistency: "durable")
      assert_equal user_data, cluster.get("users.grace", as: ClusterUserData)

      # Multi-slot pipeline spanning different slots and nodes
      pipe_results = cluster.pipeline([
        ["set", "sessions.s1.count", 10],
        ["set", "sessions.s2.count", 20],
        ["set", "users.1.name", "Ada"],
        ["incr", "sessions.s1.count", 5],
        ["incr", "sessions.s2.count", 7],
        ["get", "sessions.s1.count"],
        ["get", "sessions.s2.count"],
        ["get", "users.1.name"]
      ])
      assert_equal [true, true, true, 15, 27, 15, 27, "Ada"], pipe_results

      # Find which node is currently the primary for slot 140 ("sessions.s1"), and kill it!
      topo = cluster.cluster_topology
      primary_id = topo["slots"][140]["primary"]
      primary_port = topo["nodes"][primary_id]["port"]
      kill_idx = ports.index(primary_port)
      assert kill_idx, "Could not locate primary port #{primary_port} among #{ports}"

      Process.kill("KILL", pids[kill_idx])
      Process.waitpid(pids[kill_idx]) rescue nil
      pids[kill_idx] = nil

      # Writes to the killed primary's slot must automatically fail over and succeed idempotently
      new_val = cluster.incr("sessions.s1.count", 10)
      assert_equal 25, new_val
      assert_equal true, cluster.set("sessions.s1.after_failover", "survived", consistency: "durable")
      assert_equal "survived", cluster.get("sessions.s1.after_failover")

      # Multi-slot pipeline also succeeds after failover
      after_pipe = cluster.pipeline([
        ["get", "sessions.s1.count"],
        ["get", "sessions.s2.count"],
        ["set", "sessions.s1.pipe_ok", true]
      ])
      assert_equal [25, 27, true], after_pipe
    end
  ensure
    pids&.each { |pid| stop_process(pid) if pid }
    FileUtils.rm_rf(tmp_dir) if tmp_dir && File.exist?(tmp_dir)
  end
end
