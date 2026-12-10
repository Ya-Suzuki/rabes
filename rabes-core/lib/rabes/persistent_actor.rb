# frozen_string_literal: true

module Rabes
  # イベントソーシングされるアクター（集約）の定義と、それを操作するハンドル。
  #
  # サブクラスは initial_state / handle / apply_event を定義する。これらは
  # シャードRactorの中で呼ばれる。インスタンス（BankAccount.new("id")）は
  # Ractorもスレッドも持たない軽いハンドルで、コマンドをActorSystemに転送するだけ。
  # アクターの状態はシャードのメモリ上にあり、無ければイベントから復元される。
  #
  # handle の中で他のアクターのハンドルを作り、非同期のコマンドを送ることができる:
  #
  #   def handle(command, state)
  #     case command
  #     in Transfer(to:, amount:)
  #       BankAccount.new(to).deposit_later(amount)   # send_command を使うメソッド
  #       [:persist, MoneyWithdrawn[amount]]
  #     end
  #   end
  #
  # 送信はイベントの永続化が成功した後に行われる（at-most-once）。
  class PersistentActor
    attr_reader :id

    class << self
      def stream_id(id)
        "#{name}-#{id}"
      end

      # このクラスのスナップショット間隔（イベント数）を決める。nil / false で無効。
      # 指定しなければシステムの設定（snapshot_every）に従う
      #
      #   class Ledger < Rabes::PersistentActor
      #     snapshot_every 500
      #   end
      def snapshot_every(events)
        @snapshot_interval = events || false
      end

      # state の形や apply_event の意味を変えたら番号を上げる。番号の違う
      # 古いスナップショットは使われず、イベントの再生で作り直される
      def snapshot_schema(version)
        @snapshot_schema = version
      end

      def snapshot_interval(default)
        return @snapshot_interval || nil if instance_variable_defined?(:@snapshot_interval)

        superclass.respond_to?(:snapshot_interval) ? superclass.snapshot_interval(default) : default
      end

      def snapshot_schema_version
        return @snapshot_schema if instance_variable_defined?(:@snapshot_schema)

        superclass.respond_to?(:snapshot_schema_version) ? superclass.snapshot_schema_version : 1
      end

      # シャードRactor内で handle / apply_event を呼ぶためのインスタンスを作る
      def behavior(id)
        allocate.tap { |actor| actor.instance_variable_set(:@id, id) }
      end
    end

    def initialize(id, system: nil)
      @id = id
      @system = system
    end

    def stream_id
      self.class.stream_id(id)
    end

    # サブクラスでオーバーライド
    def initial_state
      {}
    end

    # サブクラスでオーバーライド
    #   => [:persist, event, ...] | [:reject, reason] | [:noop]
    def handle(command, state)
      raise NotImplementedError
    end

    # サブクラスでオーバーライド。純粋関数であること
    def apply_event(event, state)
      raise NotImplementedError
    end

    def state
      system.state_of(self.class, id)
    end

    # メモリ上の状態を解放する（Passivation）。次のコマンドで復元される
    def stop
      system.passivate(self.class, id)
    end

    protected

    # 非同期（fire & forget）。handle の中から他のアクターに送るときもこれを使う
    def send_command(command)
      system.tell(self.class, id, command)
    end

    # 同期（結果を待つ）
    def send_command_sync(command)
      system.ask(self.class, id, command)
    end

    private

    # シャードRactorの中（= handle の中で作られたハンドル）では、送信先は
    # そのシャードのOutboxになる
    def system
      @system || Ractor.current[:rabes_context] || Rabes.system
    end
  end
end
