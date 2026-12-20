# frozen_string_literal: true

module Rabes
  # 集約への参照（Akka の EntityRef に当たる）。持っているのは集約のクラスとIDだけで、
  # できるのはコマンドを送ることだけ。集約のインスタンスにも状態にも触れない。
  #
  #   ref = BankAccount.ref("123")
  #   ref.call(BankAccount::Deposit[100])  # 処理が済むまで待つ。保存後のバージョンを返す
  #   ref.tell(BankAccount::Deposit[100])  # 送るだけ
  #
  # コマンドハンドラの中でも使える。その場合 tell はイベントの保存が済んでから送られる。
  class Ref
    attr_reader :aggregate_class, :id

    def initialize(aggregate_class, id, system = nil)
      @aggregate_class = aggregate_class
      @id = id
      @system = system
    end

    def stream_id
      aggregate_class.stream_id(id)
    end

    # コマンドを送って処理が済むまで待つ。保存後のストリームのバージョンを返す
    # （イベントが無ければ今のバージョン）。
    # 拒否されたらそのとき raise された Rabes::Rejected、ハンドラのバグなら ActorCrashed、
    # メールボックスが満杯なら MailboxFull
    def call(command)
      check(command)
      system.ask(aggregate_class, id, command)
    end

    # コマンドを送るだけ（fire & forget）。結果は返らない
    def tell(command)
      check(command)
      system.tell(aggregate_class, id, command)
    end

    def ==(other)
      other.is_a?(Ref) && other.aggregate_class == aggregate_class && other.id == id
    end
    alias eql? ==

    def hash
      [Ref, aggregate_class, id].hash
    end

    def inspect
      "#<#{self.class.name} #{aggregate_class.name} #{id.inspect}>"
    end

    private

    # 知らないコマンドは送る前に断る（シャードまで行ってから失敗させない）
    def check(command)
      return if aggregate_class.handles?(command.class)

      raise UnknownCommand, "#{aggregate_class} does not handle #{command.class}"
    end

    # シャードRactorの中（= コマンドハンドラの中）では、送信先はそのシャードのOutboxになる
    def system
      @system || Ractor.current[:rabes_context] || Rabes.system
    end
  end
end
