# frozen_string_literal: true

require_relative "../lib/rabes"

class Counter < Rabes::Aggregate
  Increment = Data.define(:amount)
  Incremented = Data.define(:amount)

  def initialize
    @count = 0
  end

  command Increment do |cmd|
    sleep 0.05 # 重い処理をシミュレート
    apply Incremented[cmd.amount]
  end

  on(Incremented) { |event| @count += event.amount }
end

Rabes.configure { |c| c.event_store = Rabes::EventStore::Memory.new }

# 読みモデル: イベントハンドラで合計を数える（tell でも呼ばれる）
totals = Hash.new(0)
Rabes.subscribe(Counter::Incremented) do |event, metadata|
  totals[metadata[:actor_id]] += event.amount
  puts "[Handler] #{metadata[:actor_id]} +#{event.amount} (version #{metadata[:version]})"
end

puts "=== tell（非同期） ==="
counter = Counter.ref("async")
started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
counter.tell(Counter::Increment[1])
counter.tell(Counter::Increment[2])
counter.tell(Counter::Increment[3])
puts "3 commands sent in #{((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round(2)}ms"

sleep 0.01 until totals["async"] == 6
puts "read model reached 6"

puts "\n=== call（同期） ==="
counter = Counter.ref("sync")
[1, 2, 3].each do |n|
  puts "call(Increment[#{n}]) -> version #{counter.call(Counter::Increment[n])}"
end

Rabes.shutdown
