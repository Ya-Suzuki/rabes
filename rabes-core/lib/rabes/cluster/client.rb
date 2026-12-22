# frozen_string_literal: true

module Rabes
  module Cluster
    # 他のノードへコマンドを送る。相手ごとに1本の接続を、全スレッドで共有する
    class Client
      # 1つの相手との接続と、返事待ちの呼び出し
      class Peer
        def initialize(address, secret)
          @connection = Connection.connect(address, secret)
          @address = address
          @lock = Mutex.new
          @waiting = {} # 番号 => Thread::Queue
          @next_id = 0
          @reader = Thread.new { read_replies }
        end

        def closed? = @lock.synchronize { @waiting.nil? }

        # 返事を待つ。送る前に切れていたら nil（処理されていないので、送り直してよい）
        def request(message)
          queue = Thread::Queue.new
          id = @lock.synchronize do
            return nil unless @waiting

            @waiting[@next_id += 1] = queue
            @next_id
          end

          begin
            @connection.write([id, *message])
          rescue IOError, SystemCallError
            close
          rescue StandardError
            @lock.synchronize { @waiting&.delete(id) }
            raise
          end
          queue.pop
        end

        # 返事の要らない知らせ
        def notify(message)
          @connection.write([nil, *message])
        rescue IOError, SystemCallError
          close
        end

        # 返事待ちの呼び出しを起こす。既定では、処理されたか分からない
        def close(reply = "disconnected")
          waiting = @lock.synchronize do
            taken = @waiting
            @waiting = nil
            taken
          end
          @connection.close
          waiting&.each_value { |queue| queue << [reply, @address] }
        end

        private

        def read_replies
          while (id, *reply = @connection.read)
            # 相手が止まる。処理した分の返事はもう届いているので、残りは送り直してよい
            return close("not_owner") if reply == ["closing"]

            @lock.synchronize { @waiting&.delete(id) }&.push(reply)
          end
        rescue IOError, SystemCallError, JSON::ParserError
          nil
        ensure
          close
        end
      end

      def initialize(secret)
        @secret = secret
        @lock = Mutex.new
        @peers = {}
        @failures = {} # address => [時刻, 例外]
        @connecting = Hash.new { |locks, address| locks[address] = Mutex.new }
      end

      # シャードの返信と同じ形で返す。つながらなければ Connection::Refused
      def command(address, actor_class, id, command)
        message = [actor_class.name, Codec.dump(id), Codec.dump(command)]
        reply = nil
        reply = peer(address).request(message) until reply
        decode(reply)
      end

      # 担当の表が変わったことを知らせる。届かなくても、相手は自分の間隔で読み直す
      def notify_refresh(address)
        peer(address).notify(["refresh"])
      rescue Connection::Refused
        nil
      end

      # 参加者でなくなった相手との接続を切る。応答の無い相手を待ち続けないように
      def keep_only(addresses)
        gone = @lock.synchronize do
          left = @peers.keys - addresses
          @failures = @failures.slice(*addresses)
          left.map { |address| @peers.delete(address) }
        end
        gone.each(&:close)
      end

      def close = keep_only([])

      private

      def peer(address)
        connecting = @lock.synchronize { @connecting[address] }
        started = Cluster.now
        connecting.synchronize do
          current = @lock.synchronize { @peers[address] }
          return current if current && !current.closed?

          # 待っている間に他のスレッドが失敗していたら、同じ相手に1人ずつ試し直さない
          failed_at, error = @failures[address]
          raise error if failed_at && failed_at >= started

          begin
            Peer.new(address, @secret).tap { |created| @lock.synchronize { @peers[address] = created } }
          rescue Connection::Refused => e
            @failures[address] = [Cluster.now, e]
            raise
          end
        end
      end

      def decode(reply)
        case reply
        in ["rejected", class_name, message, variables]
          begin
            [:rejected, Codec.load_rejection(class_name, message, variables)]
          rescue StandardError # 新旧のコードが混ざっていて、こちらに無いクラスなど
            [:rejected_as, class_name, message]
          end
        in [type, *values]
          [type.to_sym, *values]
        end
      end
    end
  end
end
