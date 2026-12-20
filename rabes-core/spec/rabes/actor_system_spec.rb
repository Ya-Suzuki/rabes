# frozen_string_literal: true

require_relative "../../lib/rabes"
require_relative "../support/test_actors"
require_relative "../support/system_helpers"

RSpec.describe Rabes::ActorSystem do
  let(:event_store) { Rabes::EventStore::Memory.new }
  let(:options) { {} }
  let(:system) { described_class.new(event_store: event_store, shard_count: 2, **options) }

  after do
    system.stop
    event_store.close
  end

  include SystemHelpers

  describe "lightweight actors" do
    it "hosts many actors on a fixed number of Ractors" do
      system # 起動しておく
      ractors_before = Ractor.count

      1_000.times { |i| counter("c-#{i}").call(Counter::Increment[i]) }

      expect(Ractor.count).to eq(ractors_before)
      expect(system.stats[:active_count]).to eq(1_000)
      expect(system.stats[:shards].map { |s| s[:active_count] }).to all(be > 0)
      expect(count("c-42")).to eq(42)
    end

    it "always routes a stream to the same shard" do
      index = system.shard_index("Counter-a")

      expect(index).to be_between(0, 1)
      expect(Array.new(10) { system.shard_index("Counter-a") }).to all(eq(index))
    end
  end

  describe "commands" do
    it "persists the applied events and returns the new version" do
      expect(counter("a").call(Counter::Increment[5])).to eq(1)
      expect(counter("a").call(Counter::Increment[2])).to eq(2)
      expect(event_store.read_stream("Counter-a")).to eq([Counter::Incremented[5], Counter::Incremented[2]])
      expect(count("a")).to eq(7)
    end

    it "persists several events from one command atomically" do
      expect(counter("a").call(Counter::IncrementTwice[3])).to eq(2)
      expect(count("a")).to eq(6)
      expect(event_store.stream_size("Counter-a")).to eq(2)
    end

    it "returns the current version when nothing is applied" do
      counter("a").call(Counter::Increment[1])

      expect(counter("a").call(Counter::Increment[0])).to eq(1)
      expect(event_store.stream_size("Counter-a")).to eq(1)
    end

    it "returns nothing for tell" do
      expect(counter("a").tell(Counter::Increment[1])).to be_nil
    end

    it "refuses an unknown command before sending it" do
      expect { counter("a").call(LimitedCounter::Increment[1]) }
        .to raise_error(Rabes::UnknownCommand, /Counter does not handle LimitedCounter::Increment/)
    end

    it "crashes the actor when it applies an event it has no handler for" do
      expect { counter("a").call(Counter::ApplyUnknown[]) }
        .to raise_error(Rabes::ActorCrashed, /UnknownEvent: Counter has no handler for Counter::Unhandled/)
      expect(event_store.stream_size("Counter-a")).to eq(0)
    end
  end

  describe "rejection" do
    let(:system) { described_class.new(event_store: event_store, shard_count: 1) }

    it "raises the aggregate's own error to the caller" do
      counter("a").call(Counter::Increment[3])
      actor = LimitedCounter.ref("a", system: system)
      actor.call(LimitedCounter::Increment[8])

      expect { actor.call(LimitedCounter::Increment[5]) }
        .to raise_error(LimitedCounter::LimitExceeded, "8 + 5 > 10")
      expect(event_store.stream_size("LimitedCounter-a")).to eq(1)
      expect(system.stats[:shards].first).to include(crashes: 0, active_count: 2)
    end

    it "discards the events applied before the rejection" do
      counter("a").call(Counter::Increment[1])

      expect { counter("a").call(Counter::IncrementThenReject[5]) }.to raise_error(Counter::Refused)
      expect(event_store.stream_size("Counter-a")).to eq(1)
      expect(count("a")).to eq(1) # apply で変わった状態は捨てて、イベントから作り直す
    end

    it "falls back to a plain Rejected when the error cannot leave the shard" do
      expect { counter("a").call(Counter::RejectUnsendable[]) }
        .to raise_error(Rabes::Rejected, "Counter::UnsendableRefusal: cannot be copied")
    end

    it "does not send messages from a rejected command" do
      expect { counter("a").call(Counter::ForwardThenReject["b", 9]) }.to raise_error(Counter::Refused)
      counter("a").call(Counter::Forward["b", 1])

      eventually { event_store.stream_size("Counter-b") == 1 }
      expect(event_store.read_stream("Counter-b")).to eq([Counter::Incremented[1]])
    end

    it "processes async commands in order" do
      actor = counter("a")
      (1..10).each { |i| actor.tell(Counter::Increment[i]) }

      expect(count("a")).to eq(55) # 同じシャードのメールボックスに並ぶので、peek は後になる
      expect(event_store.read_stream("Counter-a").map(&:amount)).to eq((1..10).to_a)
    end
  end

  describe "mailboxes" do
    let(:port) { Ractor::Port.new }
    let(:system) do
      described_class.new(event_store: event_store, shard_count: 1, throughput: 2, publisher_port: port)
    end

    # シャードを塞いでおき、その間に送ったメッセージが全部メールボックスに溜まった
    # 状態から処理が始まるようにする
    def while_shard_is_busy
      counter("blocker").tell(Counter::Sleep[0.2])
      yield
    end

    def published_actor_ids(count)
      Array.new(count) { port.receive.last[:actor_id] }
    end

    it "does not let a busy actor starve the others" do
      while_shard_is_busy do
        6.times { counter("busy").tell(Counter::Increment[1]) }
        counter("other").tell(Counter::Increment[1])
      end

      # busyに6件溜まっていても、2件(throughput)処理したところでotherに順番が回る
      expect(published_actor_ids(7)).to eq(%w[busy busy other busy busy busy busy])
    end

    it "takes turns between actors that both have a backlog" do
      while_shard_is_busy do
        4.times { counter("a").tell(Counter::Increment[1]) }
        4.times { counter("b").tell(Counter::Increment[1]) }
      end

      expect(published_actor_ids(8)).to eq(%w[a a b b a a b b])
    end

    it "keeps each actor's messages in arrival order" do
      while_shard_is_busy do
        (1..7).each { |i| counter("a").tell(Counter::Increment[i]) }
        (1..7).each { |i| counter("b").tell(Counter::Increment[i * 10]) }
      end

      expect(count("a")).to eq(28)
      expect(event_store.read_stream("Counter-a").map(&:amount)).to eq((1..7).to_a)
      expect(event_store.read_stream("Counter-b").map(&:amount)).to eq((1..7).map { |i| i * 10 })
    end

    it "reports the backlog in stats" do
      counter("blocker").tell(Counter::Sleep[0.3])
      sleep 0.05 # blockerの処理が始まるのを待つ
      3.times { counter("a").tell(Counter::Increment[1]) }

      # statsはシャード宛てなので、次の振り分けのタイミングで（aの処理より前に）答えが返る
      expect(system.stats).to include(queued: 3)
      expect(count("a")).to eq(3)
      expect(system.stats).to include(queued: 0)
    end

    it "finishes queued messages before stopping" do
      while_shard_is_busy do
        5.times { counter("a").tell(Counter::Increment[1]) }
      end
      system.stop

      expect(event_store.stream_size("Counter-a")).to eq(5)
    end
  end

  describe "bounded mailbox" do
    let(:system) { described_class.new(event_store: event_store, shard_count: 1, mailbox_capacity: 3) }

    it "refuses messages beyond the capacity without affecting other actors" do
      counter("blocker").tell(Counter::Sleep[0.2])
      sleep 0.05 # blockerの処理が始まるのを待つ
      5.times { counter("a").tell(Counter::Increment[1]) } # 4件目と5件目は溢れる

      expect { counter("a").call(Counter::Increment[1]) }.to raise_error(Rabes::MailboxFull, /Counter-a/)
      expect(counter("b").call(Counter::Increment[1])).to eq(1)

      expect(count("a")).to eq(3)
      expect(system.stats).to include(dropped: 3, queued: 0)
    end

    it "accepts messages again once the backlog is processed" do
      counter("blocker").tell(Counter::Sleep[0.1])
      sleep 0.05
      4.times { counter("a").tell(Counter::Increment[1]) }

      expect(count("blocker")).to eq(0) # blockerの後ろに並ぶので、aの処理も済んでいる
      expect(counter("a").call(Counter::Increment[1])).to eq(4)
      expect(count("a")).to eq(4)
    end
  end

  describe "actor-to-actor messaging" do
    # 別々のシャードに載る2つのID
    let(:ids) { %w[a b c d e f].group_by { |id| system.shard_index("Counter-#{id}") }.values_at(0, 1).map(&:first) }

    it "delivers a message sent from handle to an actor on another shard" do
      from, to = ids

      expect(counter(from).call(Counter::Forward[to, 5])).to eq(1)

      eventually { count(to) == 5 }
      expect(count(from)).to eq(5)
    end

    context "with a single shard" do
      let(:system) { described_class.new(event_store: event_store, shard_count: 1) }

      it "delivers to an actor on the same shard" do
        counter("a").call(Counter::Forward["b", 5])

        eventually { count("b") == 5 }
      end

      it "delivers to itself" do
        counter("a").call(Counter::Forward["a", 5])

        eventually { count("a") == 10 }
      end

      it "keeps the order of messages from one sender" do
        (1..5).each { |i| counter("a").call(Counter::Forward["b", i]) }

        eventually { event_store.stream_size("Counter-b") == 5 }
        expect(event_store.read_stream("Counter-b").map(&:amount)).to eq((1..5).to_a)
      end

      it "sends nothing when the command crashes" do
        expect { counter("a").call(Counter::ForwardThenCrash["b", 99]) }.to raise_error(Rabes::ActorCrashed)
        counter("a").call(Counter::Forward["b", 1])

        eventually { count("b").positive? }
        expect(event_store.read_stream("Counter-b").map(&:amount)).to eq([1])
      end

      it "sends once when the command is retried after a conflict" do
        counter("a").call(Counter::Increment[1])
        event_store.append("Counter-a", Counter::Incremented[1]) # 別ライターが先に書く → 1回目は競合

        counter("a").call(Counter::Forward["b", 5])
        counter("a").call(Counter::Forward["b", 7])

        eventually { event_store.stream_size("Counter-b") == 2 }
        expect(event_store.read_stream("Counter-b").map(&:amount)).to eq([5, 7])
      end

      it "does not let an actor wait for another actor" do
        expect { counter("a").call(Counter::AskInside["b"]) }
          .to raise_error(Rabes::ActorCrashed, /cannot wait for another aggregate/)
      end
    end
  end

  describe "event publishing" do
    it "publishes persisted events with metadata" do
      port = Ractor::Port.new
      system = described_class.new(event_store: event_store, shard_count: 1, publisher_port: port)

      Counter.ref("a", system: system).call(Counter::IncrementTwice[2])

      expect(port.receive).to eq([:publish, Counter::Incremented[2],
                                  { stream_id: "Counter-a", actor_id: "a", version: 1 }])
      expect(port.receive.last[:version]).to eq(2)
    ensure
      system.stop
    end
  end

  describe "actor crash (let it crash)" do
    let(:system) { described_class.new(event_store: event_store, shard_count: 1) }

    it "raises ActorCrashed to the caller" do
      expect { counter("a").call(Counter::Crash[]) }.to raise_error(Rabes::ActorCrashed, /Counter-a: RuntimeError: boom/)
    end

    it "discards only the crashed actor and recovers it from events" do
      counter("a").call(Counter::Increment[10])
      counter("b").call(Counter::Increment[20])

      expect { counter("a").call(Counter::Crash[]) }.to raise_error(Rabes::ActorCrashed)

      stats = system.stats[:shards].first
      expect(stats).to include(active_count: 1, crashes: 1) # bは同じシャードで生きたまま
      expect(count("b")).to eq(20)
      expect(count("a")).to eq(10)
      expect(counter("a").call(Counter::Increment[1])).to eq(2)
    end
  end

  describe "optimistic concurrency" do
    it "re-evaluates the command against fresh state when another writer got in first" do
      actor = LimitedCounter.ref("a", system: system)
      actor.call(LimitedCounter::Increment[4])

      # 別プロセスのライターを模して、アクターを通さずに直接書く
      event_store.append("LimitedCounter-a", LimitedCounter::Incremented[5])

      # キャッシュ(4)のままなら通ってしまうが、読み直した状態(9)では上限超え
      expect { actor.call(LimitedCounter::Increment[2]) }.to raise_error(LimitedCounter::LimitExceeded)
      expect(actor.call(LimitedCounter::Increment[1])).to eq(3)
      expect(count("a", LimitedCounter)).to eq(10)
      expect(event_store.stream_size("LimitedCounter-a")).to eq(3)
    end
  end

  describe "passivation" do
    context "when idle" do
      let(:options) { { passivate_after: 0.1 } }

      it "releases idle actors and rehydrates them on demand" do
        counter("a").call(Counter::Increment[7])
        expect(system.stats[:active_count]).to eq(1)

        eventually { system.stats[:active_count].zero? }

        expect(count("a")).to eq(7)
      end
    end

    context "when over capacity" do
      let(:system) { described_class.new(event_store: event_store, shard_count: 1, max_actors_per_shard: 3) }

      it "evicts the least recently used actor" do
        %w[a b c].each { |id| counter(id).call(Counter::Increment[1]) }
        count("a") # aを使う → 最も古いのはb
        counter("d").call(Counter::Increment[1])

        expect(system.stats[:active_count]).to eq(3)
        expect(count("b")).to eq(1) # 追い出されてもイベントから戻る
      end
    end

    it "passivates explicitly" do
      counter("a").call(Counter::Increment[3])
      system.passivate(Counter, "a")

      expect(system.stats[:active_count]).to eq(0)
      expect(count("a")).to eq(3)
    end
  end

  describe "shard crash" do
    let(:system) { described_class.new(event_store: event_store, shard_count: 1, max_restarts: 2, within: 60) }

    it "wakes the waiting caller and restarts the shard" do
      counter("a").call(Counter::Increment[10])

      expect { counter("a").call(Counter::KillShard[]) }.to raise_error(Rabes::ShardUnavailable)

      eventually { system.stats[:restarts] == { 0 => 1 } }
      expect(count("a")).to eq(10)
      expect(counter("a").call(Counter::Increment[1])).to eq(2)
    end

    it "gives up after max_restarts" do
      3.times do
        expect { counter("a").call(Counter::KillShard[]) }.to raise_error(Rabes::ShardUnavailable)
        sleep 0.1
      end

      expect { count("a") }.to raise_error(Rabes::ShardUnavailable)
    end
  end
end
