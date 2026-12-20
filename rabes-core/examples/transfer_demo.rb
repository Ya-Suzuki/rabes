# frozen_string_literal: true

# アクター間メッセージング: 口座から口座への送金。
# 出金側のコマンドハンドラが、入金側の集約にコマンドを送る。

require_relative "../lib/rabes"

class Account < Rabes::Aggregate
  Deposit = Data.define(:amount)
  Transfer = Data.define(:to, :amount)

  MoneyDeposited = Data.define(:amount)
  MoneyTransferred = Data.define(:to, :amount)

  class InsufficientFunds < Rabes::Rejected; end

  attr_reader :balance

  def initialize
    @balance = 0
  end

  command(Deposit) { |cmd| apply MoneyDeposited[cmd.amount] }

  command Transfer do |cmd|
    raise InsufficientFunds, "balance is #{@balance}" if @balance < cmd.amount

    # 出金イベントの永続化が成功した後で、相手のメールボックスに届く
    Account.ref(cmd.to).tell(Deposit[cmd.amount])
    apply MoneyTransferred[cmd.to, cmd.amount]
  end

  on(MoneyDeposited) { |event| @balance += event.amount }
  on(MoneyTransferred) { |event| @balance -= event.amount }
end

Rabes.configure { |c| c.event_store = Rabes::EventStore::Memory.new }

def balances = %w[alice bob].map { |id| "#{id}=#{Rabes.system.peek(Account, id).balance}" }.join(" ")

alice = Account.ref("alice")
alice.call(Account::Deposit[1000])
puts balances

puts "transfer 300: version #{alice.call(Account::Transfer['bob', 300])}"
begin
  alice.call(Account::Transfer["bob", 5000])
rescue Account::InsufficientFunds => e
  puts "transfer 5000: rejected (#{e.message})"
end

sleep 0.1 # 入金は非同期に届く
puts balances

Rabes.shutdown
