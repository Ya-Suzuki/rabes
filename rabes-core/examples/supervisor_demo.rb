# frozen_string_literal: true

require_relative "../lib/rabes"

# 障害は2層で扱う:
#   1. アクター単位: ハンドラの例外 → そのアクターの状態だけ捨てる
#   2. シャード単位: シャードRactor自体の異常終了 → Supervisorが作り直す
class UnstableCounter < Rabes::Aggregate
  Increment = Data.define(:amount)
  Incremented = Data.define(:amount)
  CrashCommand = Data.define
  KillShard = Data.define

  # StandardErrorではない例外はシャードRactorごと落とす
  class Fatal < Exception; end # rubocop:disable Lint/InheritException

  attr_reader :count

  def initialize
    @count = 0
  end

  command(Increment) { |cmd| apply Incremented[cmd.amount] }
  command(CrashCommand) { raise "Intentional crash!" }
  command(KillShard) { raise Fatal, "Intentional shard crash!" }

  on(Incremented) { |event| @count += event.amount }
end

system = Rabes::ActorSystem.new(
  event_store: Rabes::EventStore::Memory.new,
  shard_count: 1, # 2つのアクターが同じシャードに載ることを見せるため
  max_restarts: 3,
  within: 10
)

def counts(system) = "a=#{system.peek(UnstableCounter, 'a').count} b=#{system.peek(UnstableCounter, 'b').count}"

puts "=== Supervisor Demo ==="

a = UnstableCounter.ref("a", system: system)
b = UnstableCounter.ref("b", system: system)
a.call(UnstableCounter::Increment[10])
b.call(UnstableCounter::Increment[20])
puts "#{counts(system)} active=#{system.stats[:active_count]}"

puts "\n--- 1. Actor crash ---"
begin
  a.call(UnstableCounter::CrashCommand[])
rescue Rabes::ActorCrashed => e
  puts "Caller got: #{e.message}"
end
puts "active=#{system.stats[:active_count]} (aだけ破棄、bは同じシャードで生存)"
puts "#{counts(system)} (aはイベントから復元)"

puts "\n--- 2. Shard crash ---"
begin
  a.call(UnstableCounter::KillShard[])
rescue Rabes::ShardUnavailable => e
  puts "Caller got: #{e.message}"
end
sleep 0.2
puts "restarts=#{system.stats[:restarts].inspect}"
puts "#{counts(system)} (新しいシャードRactor上で復元)"

a.call(UnstableCounter::Increment[5])
puts "After Increment[5]: #{counts(system)}"

system.stop
puts "\nSystem stopped."
