# rabes

**Ractor-based Actor Event Sourcing for Ruby** (Ruby 4.0+)

Rabes runs many lightweight, event-sourced actors on a small number of shard Ractors, Akka-style.
Commands are handled in parallel across cores, events are persisted with optimistic locking,
and state is rebuilt from events (with snapshots) whenever an actor is activated.

- Documentation: https://ya-suzuki.github.io/rabes/en/ (日本語: https://ya-suzuki.github.io/rabes/)
- Source: https://github.com/Ya-Suzuki/rabes
- Rails integration: the [`rabes-rails`](https://rubygems.org/gems/rabes-rails) gem

## Install

```ruby
# Gemfile
gem "rabes"
gem "pg" # for the PostgreSQL event store
```

## Example

```ruby
require "rabes"

class BankAccount < Rabes::Aggregate
  Deposit = Data.define(:amount)
  Withdraw = Data.define(:amount)
  MoneyDeposited = Data.define(:amount)
  MoneyWithdrawn = Data.define(:amount)
  class InsufficientFunds < Rabes::Rejected; end

  def initialize
    @balance = 0
  end

  command(Deposit) { |cmd| apply MoneyDeposited[cmd.amount] }

  command Withdraw do |cmd|
    raise InsufficientFunds if @balance < cmd.amount

    apply MoneyWithdrawn[cmd.amount]
  end

  on(MoneyDeposited) { |event| @balance += event.amount }
  on(MoneyWithdrawn) { |event| @balance -= event.amount }
end

Rabes.configure { |c| c.event_store = Rabes::EventStore::Memory.new }

account = BankAccount.ref("acc-1")
account.call(BankAccount::Deposit[100])  # => 1 (stream version after saving)
account.call(BankAccount::Withdraw[500]) # raises BankAccount::InsufficientFunds
```

The aggregate only decides and applies events; the shard saves them (with optimistic locking).
From the outside you hold a ref and send commands, never the aggregate itself.

See the [getting started guide](https://ya-suzuki.github.io/rabes/en/getting-started.html) for the full API.

## License

MIT
