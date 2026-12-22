# frozen_string_literal: true

module Rabes
  module Cluster
    # 担当にはならず、コマンドを担当のノードへ送るだけのプロセス（ジョブ、rake、コンソール）が
    # ActorSystem の代わりに使う。シャードもイベントストアへの接続も持たない
    class RemoteSystem
      # 担当の表を読み続ける。Router からは Membership と同じように [:refresh] を受け取る
      class Watcher
        def initialize(coordinator, interval, on_change)
          @session = coordinator.connect
          @interval = interval
          @on_change = on_change
          @requests = Thread::Queue.new
          read
          @thread = Thread.new { run }
        rescue StandardError => e
          @session&.close
          raise Error, "could not read the cluster: #{e.class}: #{e.message}"
        end

        def send(message) = @requests.closed? || @requests << message

        def stop
          @requests.close
          @thread.join
          @session.close
        end

        private

        def run
          until @requests.closed?
            request = @requests.pop(timeout: @interval)
            next if request && request.last <= @read_at # もう読み直した後

            pause = Membership::REFRESH_INTERVAL - (Cluster.now - @read_at)
            sleep pause if pause.positive?
            begin
              read
            rescue StandardError => e
              warn "[Rabes] cluster: #{e.class}: #{e.message}"
              reconnect
            end
          end
        end

        def read
          @read_at = Cluster.now
          owners, nodes = @session.view
          @on_change.call(owners.map { |node_id| nodes[node_id] }, nodes.values)
        end

        def reconnect
          @session.reconnect
        rescue StandardError
          nil # 次の間隔でまた試す
        end
      end

      attr_reader :event_store

      def initialize(options, event_store: nil)
        @event_store = event_store
        @client = Client.new(options.secret)
        @router = Router.new(address: :none, client: @client, wait: options.wait, membership: self, local: nil)
        @watcher = Watcher.new(options.coordinator, options.timing.beat, method(:update))
      end

      def ask(actor_class, id, command)
        Reply.version(@router.ask(actor_class, id, command), actor_class.stream_id(id))
      end

      def tell(actor_class, id, command)
        @router.local_tell?(actor_class, id, command)
        nil
      end

      def peek(*)
        raise Error, "this process does not hold aggregates (it only sends commands to the cluster)"
      end
      alias passivate peek

      def stats = { shard_count: 0, active_count: 0, queued: 0 }

      # まだ送っていない tell を待ってから止まる
      def stop
        @router.drain(@router.wait)
        @watcher.stop
        @client.close
      end

      # Router からの [:refresh]
      def send(message) = @watcher.send(message)

      private

      def update(owners, members)
        @router.update(owners)
        @client.keep_only(members)
      end
    end
  end
end
