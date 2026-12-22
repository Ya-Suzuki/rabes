# frozen_string_literal: true

module Rabes
  module Cluster
    # 他のノードから届いたコマンドをシャードに渡し、返事を送り返す。
    # 担当でなければ、さらに転送はせず not_owner を返す（送り手が表を読み直す）
    class Server
      # シャードから見た返信先。1本の接続の返信を1つのPortに集め、番号で見分ける
      ReplyTo = Data.define(:port, :request_id) do
        def send(message) = port.send([request_id, message])
      end

      attr_reader :address

      # deliver: ->(actor_class, id, command, reply_to) シャードへ渡す
      # settled: ->(reply_to) 返信が済んだ
      def initialize(host:, port:, secret:, deliver:, settled:)
        @secret = secret
        @deliver = deliver
        @settled = settled
        @listener = TCPServer.new(host, port)
        @address = "#{host}:#{@listener.addr[1]}"
        @lock = Mutex.new
        @sessions = {} # Connection => 返信用のPort
        @acceptor = Thread.new { accept }
      end

      # シャードが止まった後に呼ぶ。済んだ返信は送り終えてから閉じる
      def stop
        @listener.close
        @acceptor.join
        threads = @lock.synchronize { @sessions.values }.map do |port, writer|
          port.send([:stop])
          writer
        rescue Ractor::ClosedError
          writer
        end
        threads.each { |writer| writer.join(1) }
      end

      private

      def accept
        loop do
          socket = @listener.accept
          Thread.new { serve(Connection.new(socket)) }
        end
      rescue IOError, SystemCallError
        nil # 閉じられた
      end

      def serve(connection)
        connection.handshake(@secret, :server)
        port = Ractor::Port.new
        writer = Thread.new(port) { |own| write_replies(connection, own) }
        @lock.synchronize { @sessions[connection] = [port, writer] }

        while (message = connection.read)
          receive(message, port)
        end
      rescue Connection::Refused => e
        warn "[Rabes] cluster: refused a connection: #{e.message}"
      rescue IOError, SystemCallError, JSON::ParserError
        nil
      ensure
        connection.close
        begin
          port&.send([:stop])
        rescue Ractor::ClosedError
          nil
        end
        @lock.synchronize { @sessions.delete(connection) }
      end

      def receive(message, port)
        request_id, class_name, id, command = message
        reply_to = ReplyTo.new(port, request_id)
        actor_class = Codec.constant(class_name, Aggregate)
        command = Codec.load(command)
        unless command.is_a?(Data) && actor_class.handles?(command.class)
          raise Codec::Unsupported, "#{actor_class} does not handle #{command.class}"
        end

        @deliver.call(actor_class, Codec.load(id), command, reply_to)
      rescue Ractor::ClosedError
        nil # 返信先の接続が切れた
      rescue StandardError => e # 新旧のコードが混ざっているときなど
        reply_to.send([:undeliverable, Codec.text("#{e.class}: #{e.message}")])
      end

      # Portで受け取れるのは作ったRactorだけ（スレッドは問わない）
      def write_replies(connection, port)
        loop do
          case port.receive
          in [:stop]
            break
          in [request_id, reply]
            @settled.call(ReplyTo.new(port, request_id))
            connection.write([request_id, *encode(reply)])
          end
        end
      rescue IOError, SystemCallError
        nil
      ensure
        port.close
        connection.close
      end

      def encode(reply)
        case reply
        in [:rejected, error]
          rejection = Codec.dump_rejection(error)
          rejection ? [:rejected, *rejection] : [:rejected_as, error.class.name, Codec.text(error.message)]
        in [type, *values]
          [type, *values.map { |value| value.is_a?(String) ? Codec.text(value) : value }]
        end
      end
    end
  end
end
