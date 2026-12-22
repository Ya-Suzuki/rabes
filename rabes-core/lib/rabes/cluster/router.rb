# frozen_string_literal: true

module Rabes
  module Cluster
    # コマンドを担当のノードに届ける。担当の表は Membership から届いたものを使い、
    # 送るたびにコーディネータへ聞きには行かない
    class Router
      attr_reader :wait

      # membership: 表の読み直しを頼む相手
      # local: ->(actor_class, id, command) 自分のシャードで処理する。担当でなければ NotOwner
      def initialize(address:, client:, membership:, wait:, local:)
        @address = address
        @client = client
        @membership = membership
        @wait = wait
        @local = local
        @owners = [].freeze # スロット => 担当の address | nil
        @lock = Mutex.new
        @changed = ConditionVariable.new # 担当の表が変わった
        @tells = {} # スロット => 順番に送る tell。空になったら消す
        # 譲っている途中のスロット => [シャードから返ってきた分, 止めている分]
        @held = {}
      end

      # 新しい担当の表。担当が決まったスロットは、止めていた送信を再開する
      def update(owners)
        @lock.synchronize do
          @owners = owners
          @held.keys.select { |slot| owners[slot] }.each do |slot|
            @held.delete(slot).flatten(1).each { |message| enqueue(slot, message) }
          end
          @changed.broadcast
        end
      end

      # スロットを譲る準備。これより後の送信は、新しい担当が決まるまで止める
      def hold(slots)
        @lock.synchronize do
          @owners = @owners.dup
          slots.each do |slot|
            @owners[slot] = nil
            @held[slot] ||= [[], []] unless @tells.key?(slot)
          end
        end
      end

      def local?(stream_id) = @lock.synchronize { @owners[Cluster.slot(stream_id)] == @address }

      # 返信をシャードと同じ形で返す。先に送った tell があれば、それが済んでから送る
      def ask(actor_class, id, command)
        wait_for_tells(Cluster.slot(actor_class.stream_id(id)))
        request(actor_class, id, command)
      end

      # 担当が替わる途中なら wait 秒まで待つ
      def request(actor_class, id, command)
        slot = Cluster.slot(actor_class.stream_id(id))
        give_up = Cluster.now + @wait
        pause = 0.01

        begin
          owner = @owners[slot]
          raise NotOwner, "#{actor_class.stream_id(id)} has no owner now" unless owner
          return @local.call(actor_class, id, command) if owner == @address

          reply = @client.command(owner, actor_class, id, command)
          raise NotOwner, "#{actor_class.stream_id(id)} is not owned by #{owner}" if reply.first == :not_owner

          reply
        rescue NotOwner, Connection::Refused => e # どちらも処理されていないので、送り直してよい
          raise e.is_a?(NotOwner) ? e : ShardUnavailable.new(e.message) if Cluster.now >= give_up

          refresh
          @lock.synchronize { @changed.wait(@lock, pause) }
          pause = [pause * 2, 0.2].min
          retry
        end
      end

      # 自分が担当なら true を返し、送るのは呼び出し側に任せる。他のノード宛ては、
      # スロットごとに順番に送る
      def local_tell?(actor_class, id, command)
        slot = Cluster.slot(actor_class.stream_id(id))
        @lock.synchronize do
          return true if !@tells.key?(slot) && !@held.key?(slot) && @owners[slot] == @address

          enqueue(slot, [actor_class, id, command])
        end
        false
      end

      # 担当でなくなったシャードから戻ってきた tell を送り直す
      def resend(actor_class, id, command)
        slot = Cluster.slot(actor_class.stream_id(id))
        message = [actor_class, id, command]
        @lock.synchronize { @held.key?(slot) ? @held[slot][0] << message : enqueue(slot, message) }
      end

      # 送り終えていない tell を待つ
      def drain(timeout)
        limit = Cluster.now + timeout
        sleep 0.01 until @lock.synchronize { @tells.empty? && @held.empty? } || Cluster.now > limit
      end

      # 担当の表を読み直してもらう
      def refresh
        @membership.send([:refresh, Cluster.now])
      rescue Ractor::ClosedError
        nil
      end

      private

      def wait_for_tells(slot)
        sent = Thread::Queue.new
        @lock.synchronize do
          return unless @tells.key?(slot) || @held.key?(slot)

          enqueue(slot, sent)
        end
        until sent.pop(timeout: @wait)
          raise NotOwner, "slot #{slot} has no owner now" unless @owners[slot]
        end
      end

      # @lock を持った状態で呼ぶ
      def enqueue(slot, message)
        return @held[slot][1] << message if @held.key?(slot)
        return @tells[slot] << message if @tells.key?(slot)

        @tells[slot] = [message]
        Thread.new { send_tells(slot) }
      end

      def send_tells(slot)
        while (message = @lock.synchronize { @tells[slot].first || (@tells.delete(slot) && nil) })
          message.is_a?(Thread::Queue) ? message << true : deliver_tell(*message)
          @lock.synchronize { @tells[slot].shift }
        end
      end

      def deliver_tell(actor_class, id, command)
        case request(actor_class, id, command)
        in [:ok, _] | [:rejected | :rejected_as, *]
          nil
        in [type, *details]
          warn "[Rabes] message to #{actor_class.stream_id(id)} failed: #{[type, *details].join(' ')}"
        end
      rescue StandardError => e
        warn "[Rabes] message to #{actor_class.stream_id(id)} was not delivered: #{e.message}"
      end
    end
  end
end
