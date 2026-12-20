# frozen_string_literal: true

require_relative "../lib/rabes"

class BankAccount < Rabes::Aggregate
  # Commands
  Deposit = Data.define(:amount)
  Withdraw = Data.define(:amount)

  # Events
  MoneyDeposited = Data.define(:amount)
  MoneyWithdrawn = Data.define(:amount)

  # 拒否の理由。呼び出し側にそのまま raise される
  class InsufficientFunds < Rabes::Rejected; end

  attr_reader :balance # 確認用（peek したコピーで読む）

  def initialize
    @balance = 0
  end

  # コマンド: 判断して、起きたことを apply する。保存はしない
  command Deposit do |cmd|
    apply MoneyDeposited[cmd.amount]
  end

  command Withdraw do |cmd|
    raise InsufficientFunds, "balance is #{@balance}" if @balance < cmd.amount

    apply MoneyWithdrawn[cmd.amount]
  end

  # イベント: 状態が変わるのはここだけ
  on(MoneyDeposited) { |event| @balance += event.amount }
  on(MoneyWithdrawn) { |event| @balance -= event.amount }
end

# --- 使用例 ---
if __FILE__ == $0
  Rabes.configure do |config|
    config.event_store = Rabes::EventStore::Memory.new
  end

  account = BankAccount.ref("account-123")

  # call は処理が済むまで待ち、保存後のバージョンを返す
  puts "deposit 1000  -> version #{account.call(BankAccount::Deposit[1000])}"
  puts "withdraw 300  -> version #{account.call(BankAccount::Withdraw[300])}"

  begin
    account.call(BankAccount::Withdraw[1000])
  rescue BankAccount::InsufficientFunds => e
    puts "withdraw 1000 -> rejected (#{e.message})"
  end

  puts "events: #{Rabes.event_store.read_stream(account.stream_id).inspect}"

  # 確認用: 集約のコピーを取り出して状態を見る（アプリの読み出しは読みモデルで行う）
  puts "balance (peek): #{Rabes.system.peek(BankAccount, 'account-123').balance}"

  puts "\n--- Recovery test ---"
  Rabes.system.passivate(BankAccount, "account-123") # メモリから解放 → 次はイベントから復元
  puts "balance after recovery (peek): #{Rabes.system.peek(BankAccount, 'account-123').balance}"

  Rabes.shutdown
end
