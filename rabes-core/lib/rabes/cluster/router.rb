# frozen_string_literal: true

module Rabes
  module Cluster
    # コマンドを担当のノードに届ける。担当の表は Membership から届いたものを使い、
    # 送るたびにコーディネータへ聞きには行かない
    class Router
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
        @tells = {} # スロット => 順番に送る tell。空になったら消す
      end

      def update(owners, members)
        @owners = owners
        @client.keep_only(members)
      end

      # 返信をシャードと同じ形で返す。担当が替わる途中なら wait 秒まで待つ
      def ask(actor_class, id, command)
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

          request_refresh
          sleep pause
          pause = [pause * 2, 0.2].min
          retry
        end
      end

      # 自分が担当なら true を返し、送るのは呼び出し側に任せる。他のノード宛ては、
      # スロットごとに順番に送る
      def local_tell?(actor_class, id, command)
        slot = Cluster.slot(actor_class.stream_id(id))
        @lock.synchronize do
          return true if !@tells.key?(slot) && @owners[slot] == @address

          enqueue(slot, [actor_class, id, command])
        end
        false
      end

      # 担当でなくなったシャードから戻ってきた tell を送り直す
      def resend(actor_class, id, command)
        slot = Cluster.slot(actor_class.stream_id(id))
        @lock.synchronize { enqueue(slot, [actor_class, id, command]) }
      end

      # 送り終えていない tell を待つ
      def drain(timeout)
        limit = Cluster.now + timeout
        sleep 0.01 until @lock.synchronize { @tells.empty? } || Cluster.now > limit
      end

      private

      def request_refresh
        @membership.send([:refresh])
      rescue Ractor::ClosedError
        nil
      end

      # @lock を持った状態で呼ぶ
      def enqueue(slot, message)
        return @tells[slot] << message if @tells.key?(slot)

        @tells[slot] = [message]
        Thread.new { send_tells(slot) }
      end

      def send_tells(slot)
        while (message = @lock.synchronize { @tells[slot].first || (@tells.delete(slot) && nil) })
          deliver_tell(*message)
          @lock.synchronize { @tells[slot].shift }
        end
      end

      def deliver_tell(actor_class, id, command)
        case ask(actor_class, id, command)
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
