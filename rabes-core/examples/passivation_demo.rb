# frozen_string_literal: true

require_relative "../lib/rabes"
require_relative "bank_account"

Rabes.configure do |c|
  c.event_store = Rabes::EventStore::Memory.new
  c.passivate_after = 2 # 2秒コマンドが来なければメモリから解放
end

puts "=== Passivation Demo ==="

BankAccount.ref("account-1").call(BankAccount::Deposit[1000])
BankAccount.ref("account-2").call(BankAccount::Deposit[2000])

puts "Active actors: #{Rabes.system.stats[:active_count]}"

puts "\nWaiting 1.5 seconds, then sending a command to account-1..."
sleep 1.5
BankAccount.ref("account-1").call(BankAccount::Deposit[1])

puts "\nWaiting 1.5 more seconds (account-2 should passivate)..."
sleep 1.5
puts "Active actors: #{Rabes.system.stats[:active_count]}"

puts "\nUsing account-2 again (rehydrated from events)..."
puts "account-2 balance (peek): #{Rabes.system.peek(BankAccount, 'account-2').balance}"
puts "Active actors: #{Rabes.system.stats[:active_count]}"

Rabes.shutdown
