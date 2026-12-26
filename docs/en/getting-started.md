---
title: Get started
nav_order: 2
---

# Get started
{: .no_toc }

1. TOC
{:toc}

## Requirements

| Item | Requirement |
|---|---|
| Ruby | 4.0 or later (uses `Ractor::Port`). 4.1 recommended: allocation-heavy work scales across shards |
| Database | PostgreSQL through the `pg` gem. Drivers that cannot run inside Ractors (`sqlite3`, `mysql2`) are not supported |
| Rails (rabes-rails) | 7.0 or later. The sample app is tested on 8.1 |

Tests and demos can use the in-memory event store, so PostgreSQL is optional.

## Install

```ruby
# Gemfile
gem "rabes"

# For Rails
gem "rabes-rails"
```

## Define an aggregate

Subclass `Rabes::Aggregate`. An aggregate receives a command, decides, and `apply`s the events that happened. It does not save anything: the shard saves the events, acting as the repository.

| What you write | Role |
|---|---|
| `initialize` | The initial state (instance variables). Takes no arguments; `id` is available |
| `command(CommandClass) { ... }` | Receives a command, decides, and calls `apply(event, ...)`. To refuse, raise a subclass of `Rabes::Rejected` |
| `on(EventClass) { ... }` | Applies an event to the state. The only place where state changes |

```ruby
class BankAccount < Rabes::Aggregate
  # Commands
  Deposit = Data.define(:amount)
  Withdraw = Data.define(:amount)

  # Events
  MoneyDeposited = Data.define(:amount)
  MoneyWithdrawn = Data.define(:amount)

  # Rejections
  class InsufficientFunds < Rabes::Rejected; end

  def initialize
    @balance = 0
  end

  command Deposit do |cmd|
    apply MoneyDeposited[cmd.amount]
  end

  command Withdraw do |cmd|
    raise InsufficientFunds, "balance is #{@balance}" if @balance < cmd.amount

    apply MoneyWithdrawn[cmd.amount]
  end

  on(MoneyDeposited) { |event| @balance += event.amount }
  on(MoneyWithdrawn) { |event| @balance -= event.amount }
end
```

{: .important }
Define commands and events with `Data.define`: they are immutable values that can be passed between Ractors. Handlers run inside a shard Ractor, so touch nothing but the command or event and the aggregate's own state (no globals, no Active Record). Handler blocks cannot use local variables from outside the block either (you get an error when defining them); constants and methods are fine.

## Configure

```ruby
Rabes.configure do |c|
  # In memory (for tests)
  c.event_store = Rabes::EventStore::Memory.new

  # PostgreSQL (for production). Create the tables with Rabes::EventStore::Postgres.create_schema
  # c.event_store = Rabes::EventStore::Postgres.new(host: "localhost", dbname: "myapp", user: "app", password: "...")
end
```

Every other setting is optional.

| Setting | Default | Meaning |
|---|---|---|
| `shard_count` | number of cores | Number of shard Ractors. Sets parallelism, not the number of actors |
| `passivate_after` | 300 | Release an actor from memory after this many idle seconds |
| `max_actors_per_shard` | 10,000 | Actors one shard keeps in memory; beyond this, the least recently used are released |
| `throughput` | 5 | Messages one actor handles in a row before the shard moves on |
| `mailbox_capacity` | unlimited | Messages one actor can have queued |
| `snapshot_every` | 100 | Save a snapshot every this many events. `false` disables snapshots |
| `rebalance` | `true` | Move actors to idle shards when load is uneven (self-tuning) |

## Use it

From the outside you create a reference (`Rabes::Ref`) and send commands to it. You never touch the aggregate instance.

```ruby
account = BankAccount.ref("account-123")
account.call(BankAccount::Deposit[1000])  # => 1 (the version after saving)
account.call(BankAccount::Withdraw[5000]) # raises BankAccount::InsufficientFunds
account.tell(BankAccount::Deposit[10])    # => nil (just sends)
```

A ref only holds the class and the ID; create as many as you like. The aggregate instance lives inside a shard Ractor and is rebuilt from its snapshot and events when it is not in memory.

| Call | Result or error |
|---|---|
| `call` | The stream version after saving (the current version if nothing was applied) |
| `tell` | `nil` (does not wait for a reply) |
| The aggregate refused | The `Rabes::Rejected` subclass raised by the command handler, as is |
| A handler raised anything else | `Rabes::ActorCrashed` |
| The aggregate has no handler for the command | `Rabes::UnknownCommand`, before sending |
| The mailbox is full | `Rabes::MailboxFull` |
| The shard is not running | `Rabes::ShardUnavailable` |

`call` returns no data. Like CQRS commands, results are read from read models built from events. The returned version tells you whether a read model has caught up.

## Test an aggregate

An aggregate is a plain object, so you can test it without shards or a store: build it from past events (given), give it a command (when), and check the applied events (then).

```ruby
account = BankAccount.replay([BankAccount::MoneyDeposited[100]])
account.handle(BankAccount::Withdraw[30])
account.pending_events # => [BankAccount::MoneyWithdrawn[30]]
```

To check state in tests that go through the ActorSystem, `Rabes.system.peek(BankAccount, "account-123")` returns a copy of the aggregate. It is for tests and debugging, not for application reads.

## Subscribe to events

```ruby
Rabes.subscribe(BankAccount::MoneyDeposited) do |event, metadata|
  # metadata: { stream_id: "BankAccount-account-123", actor_id: "account-123", version: 3 }
  puts "#{event.amount} deposited to #{metadata[:actor_id]}"
end

Rabes.subscribe_all { |event, metadata| ... } # every event
```

{: .warning }
Handlers are called at most once, and only in the process that wrote the event. If the process dies right after writing, the handler never sees that event. For read models that must not miss anything, see [the sample app](sample-app.html#read-models).
