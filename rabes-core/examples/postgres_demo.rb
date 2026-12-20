# frozen_string_literal: true

require "securerandom"
require_relative "../lib/rabes"
require_relative "bank_account"

# 設定（環境変数 or 直接指定）
Rabes.configure do |c|
  c.shard_count = 3 # シャードRactor数 = PostgreSQLコネクション数（+メイン用1本）
  # c.postgres_host = "localhost"  # デフォルト or ENV["RABES_POSTGRES_HOST"]
  # c.postgres_database = "rabes_development"
end

# スキーマ作成
Rabes::EventStore::Postgres.create_schema(**Rabes.configuration.postgres_options)

# EventStore作成（設定を自動で読み込む）
event_store = Rabes::EventStore::Postgres.new
Rabes.configure { |c| c.event_store = event_store }

def balance(account) = Rabes.system.peek(BankAccount, account.id).balance # 確認用

def withdraw(account, amount)
  "version #{account.call(BankAccount::Withdraw[amount])}"
rescue BankAccount::InsufficientFunds => e
  "rejected (#{e.message})"
end

puts "=== PostgreSQL EventStore Demo ==="

accounts = Array.new(5) { BankAccount.ref("account-#{SecureRandom.hex(4)}") }

puts "\n--- Shard distribution ---"
accounts.each_with_index do |account, i|
  account.call(BankAccount::Deposit[1000 * (i + 1)])
  puts "Account #{i}: balance=#{balance(account)} shard=#{Rabes.system.shard_index(account.stream_id)}"
end
puts "Actors per shard: #{Rabes.system.stats[:shards].map { |s| s[:active_count] }.inspect}"

puts "\n--- Single account test ---"
account = accounts.first
puts "Withdraw(300): #{withdraw(account, 300)}, balance=#{balance(account)}"
puts "Withdraw(10000): #{withdraw(account, 10_000)}"

puts "\n--- Recovery test ---"
Rabes.system.passivate(BankAccount, account.id) # メモリから解放 → 次のアクセスでPostgreSQLから復元
puts "Recovered balance: #{balance(account)}"

puts "\n--- Optimistic concurrency test ---"
# 別プロセスのライターを模して、アクターを通さずに直接書く
event_store.append(account.stream_id, BankAccount::MoneyWithdrawn[700])
# アクターのキャッシュは古いが、競合を検知して最新状態(0)で判定し直す
puts "Withdraw(100) after external write: #{withdraw(account, 100)}"
puts "Balance: #{balance(account)}"

Rabes.shutdown
