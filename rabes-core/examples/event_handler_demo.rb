# frozen_string_literal: true

require_relative "../lib/rabes"
require_relative "bank_account"

Rabes.configure { |c| c.event_store = Rabes::EventStore::Memory.new }

puts "=== Event Handler Demo ==="

# イベントハンドラを登録
Rabes.subscribe(BankAccount::MoneyDeposited) do |event, metadata|
  puts "[Handler] Deposit received: #{event.amount} yen"
  puts "          Stream: #{metadata[:stream_id]}"
end

Rabes.subscribe(BankAccount::MoneyWithdrawn) do |event, metadata|
  puts "[Handler] Withdrawal: #{event.amount} yen"
end

# 全イベントをログ
Rabes.subscribe_all do |event, metadata|
  puts "[Audit] Event: #{event.class.name} at #{Time.now}"
end

# アカウント操作
account = BankAccount.new("account-1")

puts "\n--- Deposit ---"
account.deposit(1000)

puts "\n--- Withdraw ---"
account.withdraw(300)

puts "\n--- Rejected (no handler called) ---"
result = account.withdraw(10000)
puts "Result: #{result.inspect}"

puts "\nFinal balance: #{account.balance}"
