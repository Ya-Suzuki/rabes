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
    #   [:held, release]              メインが、譲るスロット宛ての送信を止めた
    #   [:refresh, requested_at]      担当の表を読み直す（転送先が違っていた、担当が替わった）
    #   [:retire, reply_port]         全部譲る。譲り終えるか、相手が居なければ返事をする
    #   [:leave, reply_port]          抜ける。シャードが止まった後に呼ぶ
    #
    # スロットを譲る手順（コマンドを失敗させず、tell の順序も保つ）:
    #
    #   1. メインに [:hold] → そのスロット宛ての送信を止める。返事は [:held]
    #   2. シャードに [:lease] → 状態を捨て、未処理のメッセージをメインへ返してから [:ack]
    #   3. 表を書き換えて相手に渡し、メインに新しい表を送る（[:owners]）
    #   4. メインが、返ってきた分 → 止めていた分の順に、新しい担当へ送る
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
        @release = 0 # 譲るたびに増える番号
        @retiring = nil # [:retire] の返事の宛先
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
        @releasing = {} # 譲ると決めたスロット => 渡す相手
        @release_generation = nil # シャードに知らせた generation。メインが止めるまでは nil
        @published = nil
        @session.retire(@node_id) if @retiring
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
          in [:held, release]
            held if release == @release
          in [:refresh, requested_at]
            refresh(requested_at)
          in [:retire, reply]
            @retiring = reply
            guard do
              @session.retire(@node_id)
              balance
            end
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
        owners, nodes, leaving = @session.view
        others = nodes.keys - leaving - [@node_id]
        quota = @retiring ? 0 : (SLOTS / (others.size + 1).to_f).ceil

        if @retiring || owned_in(owners).size >= quota
          adopt_view(owners, nodes)
          start_release(owners, others, quota) if @releasing.empty?
        elsif owners.include?(nil)
          wanted = quota - owned_in(owners).size
          @session.claim(@node_id, wanted).each { |slot| owners[slot] = @node_id }
          adopt_view(owners, nodes)
        else
          adopt_view(owners, nodes)
        end
        finish_release
        retired if @retiring && (@owned.empty? || others.empty?)
      end

      def owned_in(owners) = owners.each_index.select { |slot| owners[slot] == @node_id }

      # 続けて頼まれたら、1回の読み直しで済ませる
      def refresh(requested_at)
        return if @refreshed_at >= requested_at

        pause = REFRESH_INTERVAL - (Cluster.now - @refreshed_at)
        sleep pause if pause.positive?
        guard { adopt_view }
      end

      # 表を自分の担当に反映する。シャードに知らせてから、メインに送り先として使わせる
      def adopt_view(owners = nil, nodes = nil)
        @refreshed_at = Cluster.now unless owners
        owners, nodes = @session.view unless owners
        owned = owned_in(owners)
        changed = owned != @owned
        @owned = owned
        @releasing = @releasing.slice(*owned)
        broadcast if changed
        publish(owners.each_with_index.map { |node_id, slot| nodes[node_id] unless @releasing.key?(slot) }, nodes.values)
      end

      # 担当の表を、転送先を決める Router（メインRactor）に渡す
      def publish(owners, members)
        table = [:owners, owners, members]
        return if table == @published

        @published = Ractor.make_shareable(table)
        tell_router(@published)
      end

      def tell_router(message)
        @router.send(message)
      rescue Ractor::ClosedError
        nil
      end

      # 多すぎる分を、一番少ないノードから順に割り当てる
      def start_release(owners, others, quota)
        counts = others.to_h { |node_id| [node_id, owners.count(node_id)] }
        @owned.last([@owned.size - quota, 0].max).each do |slot|
          to, count = counts.min_by(&:last)
          break if to.nil? || (!@retiring && count >= quota)

          @releasing[slot] = to
          counts[to] += 1
        end
        return if @releasing.empty?

        @release += 1
        @release_generation = nil
        @published = nil # 途中でやめても、次の表でメインが送信を再開する
        tell_router([:hold, @releasing.keys, @release])
      end

      def held
        return if @releasing.empty? || @release_generation

        @release_generation = @generation + 1
        broadcast
        guard { finish_release }
      end

      # 全シャードが手放したのを確かめてから渡す。先に渡すと2か所で処理してしまう
      def finish_release
        return if @releasing.empty? || !@release_generation
        return unless @shards.each_key.all? { |index| (@acked[index] || 0) >= @release_generation }

        @releasing.group_by(&:last).each do |to, pairs|
          @session.hand_over(@node_id, pairs.map(&:first), to)
        end
        @owned -= @releasing.keys
        @releasing = {}
        @release_generation = nil
        adopt_view
        tell_router([:handed_over]) # 他のノードにも、すぐに読み直してもらう
        retired if @retiring && @owned.empty?
      end

      def retired
        @retiring.send(:ok)
      rescue Ractor::ClosedError
        nil
      end

      def broadcast
        slots = Array.new(SLOTS, false)
        # メインが送信を止めるまでは、譲るスロットもまだ処理する
        kept = @release_generation ? @owned - @releasing.keys : @owned
        kept.each { |slot| slots[slot] = true }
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
