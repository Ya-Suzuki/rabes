# frozen_string_literal: true

module Rabes
  # イベントソーシングされる集約。
  #
  # 集約はコマンドを受け取って判断し、起きたことをイベントとして apply するだけ。
  # 状態は集約の中（インスタンス変数）にあり、変わるのは初期化（initialize）と
  # イベントハンドラ（on）の中だけ。保存はしない。apply したイベントは未保存の
  # イベント（pending_events）として溜まり、保存はシャードがリポジトリとして行う。
  #
  #   class BankAccount < Rabes::Aggregate
  #     Deposit = Data.define(:amount)
  #     Withdraw = Data.define(:amount)
  #     MoneyDeposited = Data.define(:amount)
  #     MoneyWithdrawn = Data.define(:amount)
  #     class InsufficientFunds < Rabes::Rejected; end
  #
  #     def initialize
  #       @balance = 0
  #     end
  #
  #     command Deposit do |cmd|
  #       apply MoneyDeposited[cmd.amount]
  #     end
  #
  #     command Withdraw do |cmd|
  #       raise InsufficientFunds if @balance < cmd.amount
  #       apply MoneyWithdrawn[cmd.amount]
  #     end
  #
  #     on(MoneyDeposited) { |e| @balance += e.amount }
  #     on(MoneyWithdrawn) { |e| @balance -= e.amount }
  #   end
  #
  #   BankAccount.ref("123").call(BankAccount::Deposit[100])  # => 1（保存後のバージョン）
  #
  # 外からは ref（Rabes::Ref）でコマンドを送るだけで、集約のインスタンスには触れない。
  # インスタンスはシャードRactorの中にだけあり、無ければスナップショットとイベントから作られる。
  #
  # コマンドとイベントのハンドラはシャードRactorの中で呼ばれるので、shareable な
  # ブロックにする（外側のローカル変数は使えない。定数やメソッドは使える）。
  class Aggregate
    # フレームワークが使うインスタンス変数。スナップショットには含めない
    PENDING = :@__rabes_pending__
    INTERNAL_IVARS = [:@id, PENDING].freeze
    private_constant :PENDING, :INTERNAL_IVARS

    class << self
      # コマンドのハンドラを登録する。ブロックは集約のインスタンスの中で実行される
      def command(command_class, &block)
        register(:command, command_class, block)
      end

      # イベントのハンドラを登録する。状態を変えてよいのはここだけ
      def on(event_class, &block)
        register(:event, event_class, block)
      end

      # この集約への参照。コマンドを送ることしかできない
      def ref(id, system: nil)
        Ref.new(self, id, system)
      end

      def stream_id(id)
        "#{name}-#{id}"
      end

      # イベントを順に当てはめた集約を作る（テストや、ある時点の状態の確認に使う）。
      # 何も保存しない
      def replay(events, id: nil)
        build(id).tap { |aggregate| events.each { |event| aggregate.__send__(:replay_event, event) } }
      end

      # このクラスのスナップショット間隔（イベント数）を決める。nil / false で無効。
      # 指定しなければシステムの設定（snapshot_every）に従う
      def snapshot_every(events)
        @snapshot_interval = events || false
      end

      # 状態の形やイベントハンドラの意味を変えたら番号を上げる。番号の違う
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

      # 以下はシャードが使う

      def handles?(command_class)
        !handler_name(:command, command_class).nil?
      end

      # 新しい集約を作る。initialize より前に id を入れるので、initialize の中でも id が使える
      def build(id)
        allocate.tap do |aggregate|
          aggregate.instance_variable_set(:@id, id)
          aggregate.__send__(:initialize)
        end
      end

      # スナップショットの状態から作る。initialize を通すので、スナップショットより後に
      # 足したインスタンス変数も初期値を持つ
      def restore(id, state)
        build(id).tap do |aggregate|
          state.each { |name, value| aggregate.instance_variable_set(name, value) }
        end
      end

      # restore に渡せる状態（インスタンス変数名 => 値 のHash）か
      def restorable?(state)
        state.is_a?(Hash) && state.any? && state.keys.all? { |name| name.is_a?(Symbol) && name.start_with?("@") }
      end

      def handler_name(kind, message_class)
        message_class.ancestors.each do |klass|
          ancestors.each do |aggregate_class|
            name = aggregate_class.instance_variable_get(:"@#{kind}_handlers")&.[](klass)
            return name if name
          end
        end
        nil
      end

      private

      def register(kind, message_class, block)
        raise ArgumentError, "#{kind} handler for #{message_class} needs a block" unless block

        name = :"__rabes_#{kind}_#{message_class.name.gsub('::', '_')}"
        define_method(name, &shareable(block, kind, message_class))
        private name

        variable = :"@#{kind}_handlers"
        handlers = instance_variable_get(variable) || {}
        # シャードRactorからも読めるよう、shareable なHashに差し替える
        instance_variable_set(variable, Ractor.make_shareable(handlers.merge(message_class => name)))
        name
      end

      def shareable(block, kind, message_class)
        Ractor.make_shareable(block)
      rescue Ractor::IsolationError, ArgumentError => e
        raise ArgumentError, "#{kind} handler for #{message_class} runs inside a shard Ractor and cannot " \
                             "use local variables from outside the block (#{e.message})"
      end
    end

    attr_reader :id

    # サブクラスで状態の初期値を入れる。引数は取らない
    def initialize; end

    # コマンドを処理する。保存はしない（apply したイベントは pending_events に溜まる）。
    # 拒否するときは Rabes::Rejected のサブクラスを raise する
    def handle(command)
      name = self.class.handler_name(:command, command.class)
      raise UnknownCommand, "#{self.class} does not handle #{command.class}" unless name

      call_handler(name, command)
      nil
    end

    # apply したが、まだ保存されていないイベント
    def pending_events
      (instance_variable_get(PENDING) || []).dup.freeze
    end

    private

    # 起きたことを記録する。イベントハンドラで状態を変え、未保存のイベントとして溜める
    def apply(*events)
      events.each do |event|
        replay_event(event)
        (instance_variable_defined?(PENDING) && instance_variable_get(PENDING) ||
          instance_variable_set(PENDING, [])) << event
      end
      nil
    end

    def replay_event(event)
      name = self.class.handler_name(:event, event.class)
      raise UnknownEvent, "#{self.class} has no handler for #{event.class}" unless name

      call_handler(name, event)
    end

    # define_method にしたブロックは引数の数に厳しいので、引数を取らないブロックにも対応する
    def call_handler(name, message)
      method(name).arity.zero? ? __send__(name) : __send__(name, message)
    end

    # 以下はシャードが使う

    def take_pending_events
      events = instance_variable_get(PENDING) || []
      remove_instance_variable(PENDING) if instance_variable_defined?(PENDING)
      events
    end

    def snapshot_state
      (instance_variables - INTERNAL_IVARS).to_h { |name| [name, instance_variable_get(name)] }
    end
  end
end
