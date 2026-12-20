# frozen_string_literal: true

class Counter < Rabes::Aggregate
  Increment = Data.define(:amount)
  IncrementTwice = Data.define(:amount)
  Crash = Data.define
  KillShard = Data.define
  Sleep = Data.define(:seconds)
  SleepThenKillShard = Data.define(:seconds)
  SlowIncrement = Data.define(:amount, :seconds)
  Forward = Data.define(:target_id, :amount)
  ForwardThenCrash = Data.define(:target_id, :amount)
  ForwardThenReject = Data.define(:target_id, :amount)
  AskInside = Data.define(:target_id)
  IncrementThenReject = Data.define(:amount)
  ApplyUnknown = Data.define
  RejectUnsendable = Data.define
  Incremented = Data.define(:amount)
  Unhandled = Data.define

  class Refused < Rabes::Rejected; end

  # Procを持つのでRactorの外へコピーできない
  class UnsendableRefusal < Rabes::Rejected
    def initialize(message = "cannot be copied")
      @callback = -> {}
      super
    end
  end

  # StandardErrorではないので、アクターではなくシャードRactorごと落とす
  class Fatal < Exception; end # rubocop:disable Lint/InheritException

  attr_reader :count # テストで peek した集約の状態を確かめる

  def initialize
    @count = 0
  end

  command(Increment) { |cmd| apply Incremented[cmd.amount] unless cmd.amount.zero? }
  command(IncrementTwice) { |cmd| apply Incremented[cmd.amount], Incremented[cmd.amount] }
  command(Sleep) { |cmd| sleep cmd.seconds }
  command SleepThenKillShard do |cmd|
    sleep cmd.seconds
    raise Fatal, "shard down"
  end
  command SlowIncrement do |cmd|
    sleep cmd.seconds
    apply Incremented[cmd.amount]
  end
  command Forward do |cmd|
    Counter.ref(cmd.target_id).tell(Increment[cmd.amount])
    apply Incremented[cmd.amount]
  end
  command ForwardThenCrash do |cmd|
    Counter.ref(cmd.target_id).tell(Increment[cmd.amount])
    raise "boom after send"
  end
  command ForwardThenReject do |cmd|
    Counter.ref(cmd.target_id).tell(Increment[cmd.amount])
    raise Refused, "refused after send"
  end
  command(AskInside) { |cmd| Counter.ref(cmd.target_id).call(Increment[1]) }
  command IncrementThenReject do |cmd|
    apply Incremented[cmd.amount]
    raise Refused, "refused after apply"
  end
  command(ApplyUnknown) { apply Unhandled[] }
  command(RejectUnsendable) { raise UnsendableRefusal }
  command(Crash) { raise "boom" }
  command(KillShard) { raise Fatal, "shard down" }

  on(Incremented) { |event| @count += event.amount }
end

# クラスごとのスナップショット設定の確認用
class FrequentCounter < Counter
  snapshot_every 2
end

class NoSnapshotCounter < Counter
  snapshot_every nil
end

class MigratedCounter < Counter
  snapshot_schema 2
end

# 上限つきカウンタ。競合時にコマンドが最新状態で判定し直されることの確認用
class LimitedCounter < Rabes::Aggregate
  Increment = Data.define(:amount)
  Incremented = Data.define(:amount)
  LIMIT = 10

  class LimitExceeded < Rabes::Rejected; end

  attr_reader :count

  def initialize
    @count = 0
  end

  command Increment do |cmd|
    raise LimitExceeded, "#{@count} + #{cmd.amount} > #{LIMIT}" if @count + cmd.amount > LIMIT

    apply Incremented[cmd.amount]
  end

  on(Incremented) { |event| @count += event.amount }
end
