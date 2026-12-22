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
      # refresh: -> 担当の表が変わったと、他のノードから知らされた
      def initialize(options:, secret:, deliver:, settled:, refresh:)
        @secret = secret
        @deliver = deliver
        @settled = settled
        @refresh = refresh
        @listener = listen(options.bind_host || options.host, options.bind_port || options.port)
        # bind_port だけを変えているとき（Dockerのポート変換など）は、外から見えるほうを知らせる
        advertised = options.bind_port && options.port != 0 ? options.port : @listener.addr[1]
        @address = "#{options.host}:#{advertised}"
        @lock = Mutex.new
        @sessions = {} # Connection => [返信用のPort, 送信スレッド, 受信スレッド]
        @stopping = false
        @acceptor = Thread.new { accept }
      end

      # シャードが止まった後に呼ぶ。済んだ返信を送り終え、これ以上は処理しないと伝えて
      # から閉じる。相手は、返事の無いコマンドを別の担当へ送り直せる
      def stop
        @listener.close
        @acceptor.join
        sessions = @lock.synchronize do
          @stopping = true
          @sessions.to_a
        end
        sessions.each { |_, (port, _, _)| finish(port) }
        limit = Cluster.now + 1
        sessions.each do |connection, (_, writer, reader)|
          [writer, reader].each { |thread| thread.join([limit - Cluster.now, 0].max) }
          connection.close
        end
      end

      private

      # 範囲なら、空いている最初の番号を使う（同じマシンに複数のプロセスがあるとき）
      def listen(host, ports)
        candidates = Array(ports)
        candidates.each_with_index do |port, i|
          return TCPServer.new(host, port)
        rescue Errno::EADDRINUSE
          raise Error, "no free port in #{ports} on #{host}" if i == candidates.size - 1
        end
      end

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
        @lock.synchronize { @sessions[connection] = [port, writer, Thread.current] unless @stopping } || return

        while (message = connection.read)
          receive(message, port)
        end
      rescue Connection::Refused => e
        warn "[Rabes] cluster: refused a connection: #{e.message}"
      rescue IOError, SystemCallError, JSON::ParserError
        nil
      ensure
        connection.close
        finish(port) if port
        @lock.synchronize { @sessions.delete(connection) }
      end

      def finish(port)
        port.send([:stop])
      rescue Ractor::ClosedError
        nil
      end

      def receive(message, port)
        request_id, class_name, id, command = message
        return @refresh.call if request_id.nil? && class_name == "refresh"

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
            connection.write([nil, "closing"])
            connection.finish_writing # 受信側は、相手が閉じるまで読み続ける
            break
          in [request_id, reply]
            @settled.call(ReplyTo.new(port, request_id))
            connection.write([request_id, *encode(reply)])
          end
        end
      rescue IOError, SystemCallError
        connection.close
      ensure
        port.close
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
