# rakka

**Ractor-based Actor Event Sourcing for Ruby** (Ruby 4.0+)

Rakka runs many lightweight, event-sourced actors on a small number of shard Ractors, Akka-style.
Commands are handled in parallel across cores, events are persisted with optimistic locking,
and state is rebuilt from events (with snapshots) whenever an actor is activated.

- Documentation: https://ya-suzuki.github.io/rakka/en/ (日本語: https://ya-suzuki.github.io/rakka/)
- Source: https://github.com/Ya-Suzuki/rakka
- Rails integration: the [`rakka-rails`](https://rubygems.org/gems/rakka-rails) gem

## Install

```ruby
# Gemfile
gem "rakka"
gem "pg" # for the PostgreSQL event store
```

## Example

```ruby
require "rakka"

Deposit = Data.define(:amount)
MoneyDeposited = Data.define(:amount)

class BankAccount < Rakka::PersistentActor
  def initial_state = { balance: 0 }

  def handle(command, state)
    case command
    in Deposit(amount:) then [:persist, MoneyDeposited[amount]]
    end
  end

  def apply_event(event, state)
    case event
    in MoneyDeposited(amount:) then state.merge(balance: state[:balance] + amount)
    end
  end

  def deposit(amount) = send_command_sync(Deposit[amount])
end

Rakka.configure { |c| c.event_store = Rakka::EventStore::Memory.new }
BankAccount.new("acc-1").deposit(100)
```

See the [getting started guide](https://ya-suzuki.github.io/rakka/en/getting-started.html) for the full API.

## License

MIT
