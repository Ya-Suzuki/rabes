# frozen_string_literal: true

require_relative "../lib/rabes"
require_relative "bank_account"

Rabes.configure { |c| c.event_store = Rabes::EventStore::Memory.new }

puts "=== Event Handler Demo ==="

# イベントハンドラを登録
Rabes.subscribe(BankAccount::MoneyDeposited) do |event, metadata|
  puts "[Handler] Deposit received: #{event.amount} yen"
  puts "          Stream: #{metadata[:stream_id]} (version #{metadata[:version]})"
end

Rabes.subscribe(BankAccount::MoneyWithdrawn) do |event, _metadata|
  puts "[Handler] Withdrawal: #{event.amount} yen"
end

# 全イベントをログ
Rabes.subscribe_all do |event, _metadata|
  puts "[Audit] Event: #{event.class.name} at #{Time.now}"
end

account = BankAccount.ref("account-1")

puts "\n--- Deposit ---"
account.call(BankAccount::Deposit[1000])
sleep 0.05 # ハンドラは別スレッドで呼ばれる

puts "\n--- Withdraw ---"
account.call(BankAccount::Withdraw[300])
sleep 0.05

puts "\n--- Rejected (no event, no handler called) ---"
begin
  account.call(BankAccount::Withdraw[10_000])
rescue BankAccount::InsufficientFunds => e
  puts "Rejected: #{e.message}"
end
sleep 0.05

Rabes.shutdown
