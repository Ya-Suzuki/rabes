# frozen_string_literal: true

require "securerandom"

module Rabes
  module Cluster
    # このプロセスの参加を保ち、担当をシャードに知らせる。
    #
    # 専用のRactorで動く。メインRactorのスレッドで期限を延ばすと、重い処理でGVLを
    # 待たされている間に期限が切れるため。シャードにもメインを通さず直接知らせる。
    #
    #   [:beat]                       期限を延ばし、空きを取り、多すぎる分を譲る
    #   [:shard, index, ractor]       シャードが起動した（再起動を含む）
    #   [:ack, index, generation]     シャードが担当の変更を反映し終えた
    #   [:refresh]                    担当の表を読み直す（転送先が違っていたとき）
    #   [:leave, reply_port]          抜ける。シャードが止まった後に呼ぶ
    class Membership
      # 表の読み直しを頼まれても、この秒数より短い間隔では読まない
      REFRESH_INTERVAL = 0.05

      # 参加して、専用Ractorを返す。参加できなければ Rabes::Error
      def self.start(coordinator, event_store_connector, router_port, address:, timing: TIMING)
        ready = Ractor::Port.new
        ractor = Ractor.new(coordinator, event_store_connector, router_port, address, timing, ready,
                            name: "rabes-membership") do |coord, store, router, addr, times, port|
          membership = Rabes::Cluster::Membership.new(coord, store, router, addr, times)
          begin
            membership.join
          rescue StandardError => e
            port.send([:failed, "#{e.class}: #{e.message}"])
          else
            port.send([:joined])
            membership.run
          end
        end

        case ready.receive
        in [:joined]
          ractor
        in [:failed, message]
          raise Error, "could not join the cluster: #{message}"
        end
      ensure
        ready&.close
      end

      def initialize(coordinator, store, router_port, address, timing)
        @coordinator = coordinator
        @store = store
        @router = router_port
        @refreshed_at = 0
        @address = address
        @timing = timing
        @generation = 0
        @shards = {} # index => Ractor
        @acked = {}  # index => 反映し終えた generation
      end

      def join
        @session ||= @coordinator.connect
        node_id = SecureRandom.uuid
        started = Cluster.now
        @session.join(node_id, @address, @timing.ttl)

        @node_id = node_id
        @deadline = started + @timing.valid
        @owned = []
        @releasing = [] # 譲ると決めたスロット。全シャードが手放したら空ける
        @release_generation = nil
      end

      def run
        done = start_timer
        beat

        loop do
          case Ractor.receive
          in [:beat]
            beat
            done << true
          in [:shard, index, ractor]
            @shards[index] = ractor
            @acked.delete(index)
            grant(index)
          in [:ack, index, generation]
            @acked[index] = generation
            guard { finish_release }
          in [:refresh]
            guard { publish_owners } if Cluster.now - @refreshed_at > REFRESH_INTERVAL
          in [:leave, reply]
            guard { @session.leave(@node_id) }
            reply.send(:ok)
            break
          end
        end
      ensure
        @session&.close
      end

      private

      # 前の [:beat] が済むまで次を送らない（DBが遅いときに溜めない）
      def start_timer
        done = Thread::Queue.new
        interval = @timing.beat
        ractor = Ractor.current
        Thread.new do
          loop do
            sleep interval
            ractor.send([:beat])
            done.pop
          end
        end
        done
      end

      def beat
        guard do
          started = Cluster.now
          if @session.renew(@node_id, @timing.ttl)
            @deadline = started + @timing.valid
            broadcast # 引き取りなどに時間がかかっても期限が切れないよう、先に知らせる
          else
            warn "[Rabes] node #{@node_id} was removed from the cluster, joining again"
            join
            broadcast
          end

          take_over_dead_nodes
          balance
        end
      end

      # コーディネータにつながらない間は期限が延びず、シャードは自分で止まる
      def guard
        yield
      rescue StandardError => e
        warn "[Rabes] cluster: #{e.class}: #{e.message}"
        begin
          @session.reconnect
        rescue StandardError
          nil # 次の beat でまた試す
        end
      end

      # 締め出しが済むまでスロットは空けない。途中で自分が落ちても、別のノードがやり直せる
      def take_over_dead_nodes
        @session.dead_nodes.each do |node_id|
          @store.evict(node_id)
          @session.forget(node_id)
        end
      end

      def balance
        owners, nodes = @session.view
        @owned = owners.each_index.select { |slot| owners[slot] == @node_id }
        @releasing &= @owned
        quota = (SLOTS / nodes.size.to_f).ceil

        if @owned.size > quota
          if @releasing.empty?
            @releasing = @owned.last(@owned.size - quota)
            broadcast
            @release_generation = @generation
          end
        elsif @owned.size < quota && @releasing.empty? && owners.include?(nil)
          claimed = @session.claim(@node_id, quota - @owned.size)
          claimed.each { |slot| owners[slot] = @node_id }
          @owned |= claimed
        end
        publish_owners(owners, nodes)
        broadcast
        finish_release
      end

      # 担当の表を、転送先を決める Router（メインRactor）に渡す
      def publish_owners(owners = nil, nodes = nil)
        owners, nodes = @session.view unless owners
        @refreshed_at = Cluster.now
        table = [:owners, owners.map { |node_id| nodes[node_id] }, nodes.values]
        return if table == @published

        @published = Ractor.make_shareable(table)
        @router.send(@published)
      rescue Ractor::ClosedError
        nil
      end

      # 全シャードが手放したのを確かめてから空ける。先に空けると2か所で処理してしまう
      def finish_release
        return if @releasing.empty? || !@release_generation
        return unless @shards.each_key.all? { |index| (@acked[index] || 0) >= @release_generation }

        @session.release(@node_id, @releasing)
        @owned -= @releasing
        @releasing = []
        @release_generation = nil
        publish_owners
      end

      def broadcast
        slots = Array.new(SLOTS, false)
        (@owned - @releasing).each { |slot| slots[slot] = true }
        @generation += 1
        @lease = Ractor.make_shareable(
          Lease.new(node_id: @node_id, generation: @generation, deadline: @deadline, slots: slots)
        )
        @shards.keys.each { |index| grant(index) }
      end

      def grant(index)
        @shards[index].send([:lease, @lease, Ractor.current]) if @lease
      rescue Ractor::ClosedError
        @shards.delete(index) # 落ちた。作り直されたら [:shard] で届く
        @acked.delete(index)
      end
    end
  end
end
