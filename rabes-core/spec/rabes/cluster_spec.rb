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

  def start_node(timing: self.timing, wait: 5.0, **options)
    Rabes::ActorSystem.new(event_store: store, cluster: cluster(timing: timing, wait: wait), shard_count: 2,
                           **options)
                      .tap { |node| nodes << node }
  end

  def cluster(**options)
    Rabes::Cluster::Options.new(coordinator: Rabes::Cluster::Postgres.connector, secret: "test", host: "127.0.0.1",
                                **{ timing: timing }.merge(options))
  end

  def owned_counts = db.exec("SELECT COUNT(*) FROM rabes_slots WHERE node_id IS NOT NULL GROUP BY node_id").column_values(0).map(&:to_i).sort

  # このノードが担当か（peek は転送しない）
  def owner?(node, id)
    node.peek(Counter, id)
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
    eventually { (counts = owned_counts).size == 3 && counts.sum == 256 && counts.max <= 86 }
    eventually { ids.all? { |id| nodes.one? { |node| owner?(node, id) } } }
  end

  it "forwards commands to the owner" do
    2.times { start_node }
    eventually { owned_counts == [128, 128] }
    id = ids.find { |candidate| !owner?(nodes[0], candidate) }

    expect(Counter.ref(id, system: nodes[0]).call(Counter::Increment[1])).to eq(1)
    expect { nodes[0].peek(Counter, id) }.to raise_error(Rabes::NotOwner)
    expect(nodes[1].peek(Counter, id).count).to eq(1)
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
    node = start_node(wait: 0.2, timing: Rabes::Cluster::Timing.new(beat: 5.0, ttl: 0.6, valid: 0.3))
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

  describe "forwarding" do
    let(:remote) { ids.find { |id| !owner?(nodes[0], id) } }

    before do
      2.times { start_node }
      eventually { owned_counts == [128, 128] }
    end

    def forward(command, klass = Counter) = klass.ref(remote, system: nodes[0]).call(command)

    it "raises the same rejection as a local command" do
      expect { forward(Counter::ForwardThenReject[ids[0], 1]) }.to raise_error(Counter::Refused, "refused after send")
      expect { forward(Counter::RejectUnsendable[]) }.to raise_error(Rabes::Rejected, /UnsendableRefusal/)
    end

    it "reports crashes on the owner" do
      expect { forward(Counter::Crash[]) }.to raise_error(Rabes::ActorCrashed, /boom/)
      expect { forward(Counter::KillShard[]) }.to raise_error(Rabes::ShardUnavailable)
    end

    it "does not process a command twice when the shard dies" do
      forward(Counter::Increment[1])
      expect { forward(Counter::KillShard[]) }.to raise_error(Rabes::ShardUnavailable)
      eventually { nodes[1].peek(Counter, remote).count == 1 rescue false } # rubocop:disable Style/RescueModifier
    end

    it "handles many callers over one connection" do
      far = ids.reject { |id| owner?(nodes[0], id) }
      threads = far.first(8).map do |id|
        Thread.new { Array.new(20) { Counter.ref(id, system: nodes[0]).call(Counter::Increment[1]) } }
      end
      expect(threads.map(&:value)).to all(eq((1..20).to_a))
    end

    it "keeps the order of tell, from outside and from an actor" do
      50.times { |i| Counter.ref(remote, system: nodes[0]).tell(Counter::Increment[i + 1]) }
      eventually { store.stream_size("Counter-#{remote}") == 50 }
      expect(store.read_stream("Counter-#{remote}").map(&:amount)).to eq((1..50).to_a)

      here = ids.find { |id| owner?(nodes[0], id) }
      Counter.ref(here, system: nodes[0]).call(Counter::Forward[remote, 7])
      eventually { store.stream_size("Counter-#{remote}") == 51 }
    end

    it "sends a tell to the new owner when the table here is old" do
      router = nodes[1].instance_variable_get(:@cluster)
      address = db.exec("SELECT address FROM rabes_nodes").column_values(0)
      own = router.instance_variable_get(:@address)
      far = ids.find { |id| !owner?(nodes[1], id) }
      router.update([own] * 256) # 全部自分の担当だと思い込ませる

      Counter.ref(far, system: nodes[1]).tell(Counter::Increment[1])
      Counter.ref(far, system: nodes[1]).tell(Counter::Increment[2])
      nodes[1].instance_variable_get(:@router_port).send([:owners, nodes[0].instance_variable_get(:@cluster).instance_variable_get(:@owners), address])
      eventually { store.stream_size("Counter-#{far}") == 2 }
      expect(store.read_stream("Counter-#{far}").map(&:amount)).to eq([1, 2])
    end

    it "stops waiting for a node that was removed from the cluster" do
      listener = TCPServer.new("127.0.0.1", 0)
      silent = Thread.new do
        connection = Rabes::Cluster::Connection.new(listener.accept)
        connection.handshake("test", :server)
        connection.read && sleep
      end
      client = Rabes::Cluster::Client.new("test")
      waiting = Thread.new { client.command("127.0.0.1:#{listener.addr[1]}", Counter, "x", Counter::Increment[1]) }
      eventually { silent.status == "sleep" && waiting.status == "sleep" }
      sleep 0.1
      client.keep_only([])

      expect(waiting.value).to match([:disconnected, String])
    ensure
      silent&.kill
      listener&.close
    end

    it "refuses nodes with another secret, and garbage" do
      address = db.exec("SELECT address FROM rabes_nodes").getvalue(0, 0)
      expect { Rabes::Cluster::Connection.connect(address, "wrong") }.to raise_error(Rabes::Cluster::Connection::Refused)

      host, port = address.split(":")
      socket = TCPSocket.new(host, port)
      socket.write("GET / HTTP/1.1\r\n\r\n")
      begin
        socket.read
      rescue Errno::ECONNRESET
        nil
      end
      expect(forward(Counter::Increment[1])).to eq(1)
    end

    it "accepts only registered commands" do
      address = db.exec("SELECT address FROM rabes_nodes").getvalue(0, 0)
      connection = Rabes::Cluster::Connection.connect(address, "test")
      event = Rabes::Cluster::Codec.dump(Counter::Incremented[1])
      [["Counter", "x", event], ["Kernel", "x", event], ["Counter", "x", { "$" => "d", "c" => "Nope", "v" => {} }]].each_with_index do |message, i|
        connection.write([i, *message])
        expect(connection.read.first(2)).to eq([i, "undeliverable"])
      end
    ensure
      connection&.close
    end
  end

  describe "handing over" do
    # 期限切れや2秒おきの確認を待っていたら間に合わない設定
    let(:timing) { Rabes::Cluster::Timing.new(beat: 0.1, ttl: 30.0, valid: 20.0) }

    # 止まる・加わる間も送り続け、失敗と所要時間を集める
    def keep_calling(from, targets)
      running = true
      threads = targets.map do |id|
        Thread.new do
          count = 0
          slowest = 0
          while running
            started = Rabes::Cluster.now
            count = Counter.ref(id, system: from).call(Counter::Increment[1])
            slowest = [slowest, Rabes::Cluster.now - started].max
          end
          [count, slowest]
        end
      end
      yield
      running = false
      threads.map(&:value)
    end

    it "loses no command while nodes come and go" do
      stays = start_node
      results = keep_calling(stays, ids.first(8)) do
        sleep 0.1
        others = Array.new(2) { start_node }
        eventually { (counts = owned_counts).size == 3 && counts.sum == 256 && counts.max <= 86 }
        others.each { |node| nodes.delete(node).stop }
        eventually { owned_counts == [256] }
        sleep 0.1
      end

      results.each_with_index { |(count, _), i| expect(store.stream_size("Counter-#{ids[i]}")).to eq(count) }
      expect(results.map(&:last).max).to be < 1.5
    end

    it "moves waiting commands from a stopping node, in order" do
      stopping = start_node(shard_count: 1)
      staying = start_node
      eventually { owned_counts == [128, 128] }
      id = ids.find { |candidate| owner?(stopping, candidate) }
      ref = Counter.ref(id, system: stopping)

      ref.tell(Counter::Sleep[0.3])
      30.times { |i| ref.tell(Counter::Increment[i + 1]) }
      stopper = Thread.new { nodes.delete(stopping).stop }
      30.times do |i|
        ref.tell(Counter::Increment[i + 31])
        sleep 0.005
      end
      stopper.join

      eventually { store.stream_size("Counter-#{id}") == 60 }
      expect(store.read_stream("Counter-#{id}").map(&:amount)).to eq((1..60).to_a)
      expect(owner?(staying, id)).to be(true)
    end

    it "keeps the order of tell while a slot moves away" do
      first = start_node
      targets = ids.first(10)
      writer = Thread.new do
        300.times do |i|
          targets.each { |id| Counter.ref(id, system: first).tell(Counter::Increment[i + 1]) }
          sleep 0.001
        end
      end
      2.times { start_node }
      writer.join

      targets.each do |id|
        eventually(timeout: 8) { store.stream_size("Counter-#{id}") == 300 }
        expect(store.read_stream("Counter-#{id}").map(&:amount)).to eq((1..300).to_a)
      end
      expect(targets.any? { |id| !owner?(first, id) }).to be(true)
    end

    it "sends a call after the tells sent before it" do
      2.times { start_node }
      eventually { owned_counts == [128, 128] }
      ref = Counter.ref(ids.find { |id| !owner?(nodes[0], id) }, system: nodes[0])
      20.times { ref.tell(Counter::Increment[1]) }

      expect(ref.call(Counter::Increment[1])).to eq(21)
    end

    it "processes what is left when there is no one to hand over to" do
      node = nodes.delete(start_node(shard_count: 1)) || nodes.last
      eventually { owner?(node, ids[0]) rescue false } # rubocop:disable Style/RescueModifier
      ref = Counter.ref(ids[0], system: node)
      ref.tell(Counter::Sleep[0.1])
      10.times { ref.tell(Counter::Increment[1]) }
      node.stop

      expect(store.stream_size("Counter-#{ids[0]}")).to eq(10)
      expect(owned_counts).to eq([])
    end
  end

  describe "a process that only sends commands" do
    def client(**options)
      Rabes::Cluster::RemoteSystem.new(cluster(**options)).tap { |system| nodes << system }
    end

    it "sends commands to the owners without owning anything" do
      2.times { start_node }
      eventually { owned_counts == [128, 128] }
      system = client

      expect(ids.map { |id| Counter.ref(id, system: system).call(Counter::Increment[1]) }).to all(eq(1))
      expect(owned_counts).to eq([128, 128])
      expect { system.peek(Counter, ids[0]) }.to raise_error(Rabes::Error, /does not hold/)
      expect { LimitedCounter.ref(ids[0], system: system).call(LimitedCounter::Increment[11]) }
        .to raise_error(LimitedCounter::LimitExceeded)
    end

    it "sends every tell before it stops" do
      start_node
      eventually { owned_counts == [256] }
      system = client
      20.times { |i| Counter.ref(ids[0], system: system).tell(Counter::Increment[i + 1]) }
      system.stop

      expect(store.read_stream("Counter-#{ids[0]}").map(&:amount)).to eq((1..20).to_a)
    end

    it "follows the owner when it changes" do
      first = start_node
      eventually { owned_counts == [256] }
      system = client
      Counter.ref(ids[0], system: system).call(Counter::Increment[1])
      start_node
      nodes.delete(first).stop

      expect(Counter.ref(ids[0], system: system).call(Counter::Increment[1])).to eq(2)
    end

    it "fails when nobody owns the aggregate" do
      expect { Counter.ref(ids[0], system: client(wait: 0.1)).call(Counter::Increment[1]) }
        .to raise_error(Rabes::NotOwner, /no owner/)
    end
  end

  describe "Rabes.join_cluster" do
    around do |example|
      before = [Rabes.configuration.event_store, Rabes.configuration.cluster]
      Rabes.configure do |c|
        c.event_store = Rabes::EventStore::Postgres.new
        c.cluster = { secret: "test", host: "127.0.0.1", wait: 0.1, timing: timing }
      end
      example.run
    ensure
      Rabes.leave_cluster
      Rabes.configure { |c| c.event_store, c.cluster = before }
    end

    it "makes the process an owner only while it is joined" do
      expect { Counter.ref(ids[0]).call(Counter::Increment[1]) }.to raise_error(Rabes::NotOwner)
      expect(owned_counts).to eq([])
      Rabes.shutdown

      Rabes.join_cluster do
        eventually { owned_counts == [256] }
        expect(Counter.ref(ids[0]).call(Counter::Increment[1])).to eq(1)
      end
      expect(owned_counts).to eq([])
      expect(db.exec("SELECT * FROM rabes_nodes").ntuples).to eq(0)
    end
  end

  describe "addresses" do
    def address = db.exec("SELECT address FROM rabes_nodes ORDER BY address").column_values(0)

    it "takes free ports from a range" do
      2.times { start_node(cluster: cluster(port: 17_400..17_409)) }
      expect(address).to eq(["127.0.0.1:17400", "127.0.0.1:17401"])
      expect { Rabes::ActorSystem.new(event_store: store, cluster: cluster(port: 17_400..17_401)) }
        .to raise_error(Rabes::Error, /no free port/)
    end

    it "can announce another address than the one it listens on" do
      start_node(cluster: cluster(host: "10.0.0.5", port: 32_000, bind_host: "0.0.0.0", bind_port: 17_410))
      expect(address).to eq(["10.0.0.5:32000"])
      expect { TCPSocket.new("127.0.0.1", 17_410).close }.not_to raise_error
    end
  end

  it "works when the slot rows are missing, as after loading schema.rb" do
    db.exec("DELETE FROM rabes_slots")
    start_node
    eventually { owned_counts == [256] }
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

    expect { Rabes::ActorSystem.new(event_store: store, cluster: cluster(coordinator: connector)) }
      .to raise_error(Rabes::Error, /could not join the cluster.*rabes_slots/m)
  end

  it "needs an event store that can evict a node" do
    memory = Rabes::EventStore::Memory.new

    expect { Rabes::ActorSystem.new(event_store: memory, cluster: cluster) }
      .to raise_error(ArgumentError, /cannot be used in a cluster/)
  ensure
    memory.close
  end
end
