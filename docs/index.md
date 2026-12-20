---
title: ホーム
nav_order: 1
permalink: /
layout: landing
description: Ruby 4.0 の Ractor で動くアクター型イベントソーシングライブラリ。
---

```ruby
class BankAccount < Rabes::Aggregate
  Deposit        = Data.define(:amount)
  MoneyDeposited = Data.define(:amount)

  def initialize
    @balance = 0
  end

  # コマンド → イベント（判断して apply するだけ。保存はシャードが行う）
  command Deposit do |cmd|
    apply MoneyDeposited[cmd.amount]
  end

  # イベント → 状態（状態が変わるのはここだけ）
  on(MoneyDeposited) { |event| @balance += event.amount }
end

account = BankAccount.ref("account-123")
account.call(BankAccount::Deposit[1000]) # => 1（保存後のバージョン。再起動しても、イベントから元どおり）
```
