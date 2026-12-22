# frozen_string_literal: true

require "securerandom"
require_relative "../../lib/rabes"
require_relative "../support/test_actors"
require_relative "../support/system_helpers"

# PostgreSQLが必要。1つの ActorSystem を1つのノード（プロセス）に見立てる。
# 実際にプロセスを落とす・止める試験は spec/cluster/chaos.rb
RSpec.describe "Rabes cluster" do
  include SystemHelpers

  before(:all) do
    Rabes::EventStore::Postgres.create_schema(**Rabes.configuration.postgres_options)
    Rabes::Cluster::Postgres.create_schema
    @available = true
  rescue LoadError, StandardError => e
    @skip_reason = "PostgreSQL is not available: #{e.class}"
  end

  before do
    skip @skip_reason unless @available
    db.exec("DELETE FROM rabes_nodes; UPDATE rabes_slots SET node_id = NULL")
  end

  after { nodes.each(&:stop) }

  let(:db) { PG.connect(**Rabes.configuration.postgres_options) }
  let(:store) { Rabes::EventStore::Postgres.new }
  let(:nodes) { [] }
  let(:timing) { Rabes::Cluster::Timing.new(beat: 0.05, ttl: 1.0, valid: 0.7) }
  let(:ids) { Array.new(40) { SecureRandom.hex(4) } }

  def start_node(timing: self.timing, **options)
    Rabes::ActorSystem.new(event_store: store, cluster: Rabes::Cluster::Postgres.connector,
                           cluster_timing: timing, shard_count: 2, **options).tap { |node| nodes << node }
  end

  def owned_counts = db.exec("SELECT COUNT(*) FROM rabes_slots WHERE node_id IS NOT NULL GROUP BY node_id").column_values(0).map(&:to_i).sort

  def owner?(node, id)
    Counter.ref(id, system: node).call(Counter::Increment[0])
    true
  rescue Rabes::NotOwner
    false
  end

  it "gives every slot to a single node" do
    node = start_node

    expect(ids.map { |id| Counter.ref(id, system: node).call(Counter::Increment[1]) }).to all(eq(1))
    expect(owned_counts).to eq([256])
  end

  it "shares the slots, and each aggregate has exactly one owner" do
    3.times { start_node }
    eventually { owned_counts == [84, 86, 86] }
    eventually { ids.all? { |id| nodes.one? { |node| owner?(node, id) } } }
  end

  it "refuses commands for aggregates owned by another node without processing them" do
    2.times { start_node }
    eventually { owned_counts == [128, 128] }
    id = ids.find { |candidate| !owner?(nodes[0], candidate) }

    expect { Counter.ref(id, system: nodes[0]).call(Counter::Increment[1]) }.to raise_error(Rabes::NotOwner)
    expect { nodes[0].peek(Counter, id) }.to raise_error(Rabes::NotOwner)
    expect(store.stream_size("Counter-#{id}")).to eq(0)
  end

  it "hands slots back at once when a node stops" do
    slow = Rabes::Cluster::Timing.new(beat: 0.05, ttl: 30.0, valid: 20.0) # 期限切れでは間に合わない
    2.times { start_node(timing: slow) }
    eventually { owned_counts == [128, 128] }
    nodes.shift.stop

    eventually { owned_counts == [256] }
    eventually { ids.all? { |id| owner?(nodes[0], id) } }
  end

  it "does not reject on state that became old while another node owned the aggregate" do
    first = start_node
    actor = ->(node, id) { LimitedCounter.ref(id, system: node) }
    ids.each { |id| actor[first, id].call(LimitedCounter::Increment[10]) } # 上限まで。first のメモリに残る

    second = start_node
    eventually { owned_counts == [128, 128] }
    moved = ids.select { |id| owner_of_limited?(second, id) }
    expect(moved).not_to be_empty
    # second が担当の間に枠が空く（イベントは first を通らない）
    moved.each { |id| store.append("LimitedCounter-#{id}", LimitedCounter::Incremented[-5]) }
    nodes.delete(second).stop
    eventually { owned_counts == [256] }

    eventually { owner_of_limited?(first, moved.first) }
    expect(moved.map { |id| actor[first, id].call(LimitedCounter::Increment[1]) }).to all(eq(3))
  end

  def owner_of_limited?(node, id)
    node.peek(LimitedCounter, id)
    true
  rescue Rabes::NotOwner
    false
  end

  it "stops answering, including rejections, once its lease has expired" do
    node = start_node(timing: Rabes::Cluster::Timing.new(beat: 5.0, ttl: 0.6, valid: 0.3))
    actor = LimitedCounter.ref(ids.first, system: node)
    actor.call(LimitedCounter::Increment[10])
    expect { actor.call(LimitedCounter::Increment[1]) }.to raise_error(LimitedCounter::LimitExceeded)

    sleep 0.4 # 次の beat は5秒後なので延びない
    expect { actor.call(LimitedCounter::Increment[1]) }.to raise_error(Rabes::NotOwner)
  end

  it "keeps answering after a command that takes longer than the lease" do
    node = start_node(timing: Rabes::Cluster::Timing.new(beat: 0.05, ttl: 0.6, valid: 0.3), shard_count: 1)
    slow = Thread.new { Counter.ref("slow-#{ids[0]}", system: node).call(Counter::Sleep[0.5]) }
    sleep 0.1
    waiting = ids.map { |id| Thread.new { Counter.ref(id, system: node).call(Counter::Increment[1]) } }

    expect(slow.value).to eq(0)
    expect(waiting.map(&:value)).to all(eq(1))
  end

  it "joins again as a new node after being evicted" do
    node = start_node
    actor = Counter.ref(ids.first, system: node)
    actor.call(Counter::Increment[1])
    old = db.exec("SELECT id FROM rabes_nodes").getvalue(0, 0)

    db.exec("DELETE FROM rabes_nodes")
    store.connector.evict(old)

    eventually do
      actor.call(Counter::Increment[1]) == 2
    rescue Rabes::NotOwner, Rabes::ActorCrashed
      false
    end
    expect(db.exec("SELECT id FROM rabes_nodes").column_values(0)).not_to include(old)
  end

  it "serves again after a shard restarts" do
    node = start_node(shard_count: 1)
    actor = Counter.ref(ids.first, system: node)
    actor.call(Counter::Increment[1])
    expect { actor.call(Counter::KillShard[]) }.to raise_error(Rabes::ShardUnavailable)

    eventually do
      actor.call(Counter::Increment[1]) == 2
    rescue Rabes::ShardUnavailable
      false
    end
  end

  describe "eviction" do
    let(:node_id) { SecureRandom.uuid }

    it "cuts every connection of the node, and lets none back in" do
      journals = Array.new(3) { store.connector.connect(node_id) }
      other = store.connector.connect(SecureRandom.uuid)
      store.connector.evict(node_id)

      journals.each_with_index do |journal, i|
        expect { journal.append("Counter-#{ids[i]}", 0, [Counter::Incremented[1]]) }.to raise_error(Rabes::Fenced)
        expect(store.stream_size("Counter-#{ids[i]}")).to eq(0)
      end
      expect { store.connector.connect(node_id) }.to raise_error(Rabes::Fenced)
      expect(other.append("Counter-#{ids[3]}", 0, [Counter::Incremented[1]])).to eq(1)
    end

    it "can be repeated" do
      2.times { store.connector.evict(node_id) }
    end
  end

  it "reports a missing table when starting" do
    connector = Rabes::Cluster::Postgres.connector(**Rabes.configuration.postgres_options, options: "-c search_path=nowhere")

    expect { Rabes::ActorSystem.new(event_store: store, cluster: connector) }
      .to raise_error(Rabes::Error, /could not join the cluster.*rabes_nodes/m)
  end

  it "needs an event store that can evict a node" do
    memory = Rabes::EventStore::Memory.new

    expect { Rabes::ActorSystem.new(event_store: memory, cluster: Rabes::Cluster::Postgres.connector) }
      .to raise_error(ArgumentError, /cannot be used in a cluster/)
  ensure
    memory.close
  end
end
