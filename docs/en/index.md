---
title: Home
nav_order: 1
permalink: /en/
layout: landing
description: An actor-based event sourcing library for Ruby 4.0 Ractors.
---

```ruby
class BankAccount < Rabes::Aggregate
  Deposit        = Data.define(:amount)
  MoneyDeposited = Data.define(:amount)

  def initialize
    @balance = 0
  end

  # command → events (decide and apply; the shard saves them)
  command Deposit do |cmd|
    apply MoneyDeposited[cmd.amount]
  end

  # event → state (the only place where state changes)
  on(MoneyDeposited) { |event| @balance += event.amount }
end

account = BankAccount.ref("account-123")
account.call(BankAccount::Deposit[1000]) # => 1 (the version after saving; rebuilt from events after a restart)
```
