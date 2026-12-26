# Rabes

**Ractor-based Actor Event Sourcing for Ruby**

An actor-based event sourcing library built on Ruby's Ractor (Ruby 4.0+).
Inspired by Akka, it runs many lightweight actors on a small number of Ractors.

Rabes stands for **R**uby **A**ctor-**B**ased **E**vent **S**ourcing. It's pronounced like "raves", which is also what the author does about event sourcing.

Documentation: https://ya-suzuki.github.io/rabes/en/ (how it works and FAQ; 日本語: https://ya-suzuki.github.io/rabes/ )

## Features

- **Ractor native**: true parallelism without the GVL
- **Lightweight actors**: an actor is an entry inside a shard Ractor, not a Ractor of its own. Tens of thousands of actors still need only about one Ractor per core
- **Per-actor mailboxes**: fair scheduling, capacity limits, and messaging between actors
- **Rebalancing**: when load is uneven, busy actors move to idle shards
- **Event sourcing**: events are persisted and state is rebuilt from them
- **Actor model**: safe concurrency through message passing
- **Optimistic locking**: conflicting events are never saved
- **Snapshots**: state is saved every N events to speed up recovery
- **Passivation**: idle actors, or actors over the limit, are released from memory automatically
- **Let it crash**: an actor that raises drops its state and recovers; a shard Ractor that dies is restarted
- **EventBus**: asynchronous event handlers

## Packages

```
rabes/
├── rabes-core/               # core library (gem "rabes")
├── rabes-rails/              # Rails integration (gem "rabes-rails")
├── examples/auction_house/   # Rails sample app
└── docs/                     # documentation site (GitHub Pages)
```

## Sample app

[`examples/auction_house`](examples/auction_house) is a Rails app built around an online auction. It shows concurrent bidding with one actor per listing, time-travel views from the event history, and read models that can be rebuilt, through both a UI and commands.

## Requirements

| | |
|---|---|
| Ruby | 4.0 or later (uses `Ractor::Port`). 4.1 recommended: allocation-heavy work scales across shards |
| Database | PostgreSQL (`pg` gem). Drivers that cannot be used from Ractors (`sqlite3`, `mysql2`) are not supported |
| Rails (rabes-rails) | 7.0 or later. The sample app is tested on 8.1 |

Tests and demos can use the in-memory EventStore, so PostgreSQL is optional.

## Installation

```ruby
# Gemfile
gem "rabes"

# For Rails integration
gem "rabes-rails"
```

## Usage

### 1. Define an aggregate

An aggregate receives commands, decides, and `apply`s the events that happened. Its state lives inside it and changes only in `initialize` and the event handlers (`on`). It does not save anything: the shard saves the applied events, acting as the repository.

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

### 2. Configuration and EventStore

```ruby
Rabes.configure do |c|
  # In memory (for tests)
  c.event_store = Rabes::EventStore::Memory.new

  # PostgreSQL (for production)
  c.event_store = Rabes::EventStore::Postgres.new(
    host: "localhost",
    dbname: "myapp",
    user: "postgres",
    password: "password"
  )

  c.shard_count = 4                # number of shard Ractors (default: number of cores)
  c.passivate_after = 300          # seconds of idleness before an actor is released from memory
  c.max_actors_per_shard = 10_000  # actors a shard keeps in memory (LRU)
  c.throughput = 5                 # messages processed for one actor before moving to the next
  c.mailbox_capacity = 1_000       # messages that can queue up for one actor (default: unlimited)
  c.snapshot_every = 100           # save a snapshot every N events; false to disable
  c.rebalance = true               # move actors to idle shards when load is uneven (self-tuning)
end
```

### 3. Use it

From the outside you only hold a reference (`Rabes::Ref`) and send commands to it.

```ruby
account = BankAccount.ref("account-123")
account.call(BankAccount::Deposit[1000])  # => 1 (the stream version after saving)
account.call(BankAccount::Withdraw[300])  # => 2
account.call(BankAccount::Withdraw[5000]) # raises BankAccount::InsufficientFunds
account.tell(BankAccount::Deposit[10])    # => nil (fire & forget)
```

- `call` waits until the command is processed and returns the new stream version (the current version if nothing was applied). Like CQRS commands, it returns no data: read through read models built from events. The version lets you wait until a read model has caught up
- A rejection is the `Rabes::Rejected` raised by the command handler, re-raised in the caller as is
- State survives restarts: the aggregate is rebuilt from its snapshot and events when needed

### 4. Event handlers

```ruby
Rabes.subscribe(BankAccount::MoneyDeposited) do |event, metadata|
  # metadata: { stream_id: "BankAccount-account-123", actor_id: "account-123", version: 3 }
  puts "#{metadata[:actor_id]} received #{event.amount}"
end
```

Handlers are delivered at-most-once and only within the same process (if the process dies right after writing an event, handlers never see it). For uses that cannot miss events, such as read models, use `metadata[:version]` to ignore duplicates and fill gaps from the event store. See [`Projections` in the sample app](examples/auction_house/app/projections/projections.rb) for an example.

## Components

### Aggregate and Ref

`Rabes::Aggregate` defines an aggregate; `Rabes::Ref` refers to one (like Akka's `Behavior` and `EntityRef`). The aggregate instance lives only inside a shard Ractor and never leaves it. A ref holds just the class and the ID, and can only send commands.

```ruby
class MyAggregate < Rabes::Aggregate
  def initialize                    # initial state (no arguments; `id` is available)
  command(SomeCommand) { |cmd| ... } # decide → apply(event, ...) or raise a Rabes::Rejected
  on(SomeEvent) { |event| ... }      # the only place where state changes
end

ref = MyAggregate.ref(id)
ref.call(command)  # => version | raises the rejection, ActorCrashed, MailboxFull, ShardUnavailable
ref.tell(command)  # => nil
```

- Command and event handlers run inside a shard Ractor, so their blocks are made shareable: they can use constants and the aggregate's own methods, but not local variables from outside the block
- Sending a command the aggregate has no handler for raises `Rabes::UnknownCommand` in the caller, before it is sent
- If a handler raises anything other than `Rabes::Rejected`, the caller gets `Rabes::ActorCrashed`

Aggregates are plain objects, so you can test them without shards or a store: build one from past events, give it a command, and check the applied events.

```ruby
account = BankAccount.replay([BankAccount::MoneyDeposited[100]])  # given
account.handle(BankAccount::Withdraw[30])                          # when
account.pending_events # => [BankAccount::MoneyWithdrawn[30]]      # then
```

### ActorSystem

The set of shard Ractors. The hash of `stream_id` picks a shard (the actor's home), and commands for the same aggregate are processed one at a time on one shard.

```ruby
Rabes.system.stats
# => { shard_count: 4, active_count: 1234, queued: 0, dropped: 0,
#      migrations: 0, relocated: 0, restarts: {}, shards: [...] }

# You can also create one explicitly
system = Rabes::ActorSystem.new(event_store: store, shard_count: 2)
account = BankAccount.ref("account-123", system: system)

# For tests and debugging: a copy of the aggregate (not for application reads)
system.peek(BankAccount, "account-123")
```

The default `Rabes.system` starts on the first command.

### Mailboxes

Each actor has its own mailbox. A shard takes turns among actors with pending messages, processing up to `throughput` messages for each (the same approach as Akka's dispatcher). Even if one actor has a large backlog, other actors on the same shard get a turn every `throughput` messages. Messages to the same actor are always processed in arrival order.

With `mailbox_capacity` set, an actor whose queue reaches that size stops accepting new messages: `Ref#call` raises `Rabes::MailboxFull`, and `Ref#tell` warns and drops the message. Instead of growing memory when processing falls behind, the sender learns that the system is overloaded.

### Rebalancing

Hash-based placement evens out with many actors, but if busy actors happen to land on the same shard, that shard backs up while other cores sit idle. The ActorSystem watches the load on each shard and moves a backed-up actor, with its mailbox, to an idle shard.

There are no settings for when or what to move. Each shard measures how long a message takes and how long recovering an actor takes, and an actor is moved only when:

- some shard will be free (when every shard is busy, moving only adds overhead, so nothing happens)
- even after paying the cost of the move (including recovery), the actor's work finishes sooner than if it waited on its current shard

The check interval adapts too: short (10ms) while load is uneven, longer (up to 0.5s) otherwise.

- Message order per actor is preserved during a move
- State is not transferred; the new shard recovers it from the snapshot and events
- If the load is concentrated on a single actor, it is not moved (an actor can only be processed on one shard)

```ruby
system.migrate("BankAccount-123", 2)   # you can also move an actor manually
system.shard_index("BankAccount-123")  # => 2
```

### Messaging between actors

Inside a command handler, you can send an asynchronous command to another aggregate through its ref.

```ruby
command Transfer do |cmd|
  raise InsufficientFunds if @balance < cmd.amount

  Account.ref(cmd.to).tell(Deposit[cmd.amount])
  apply MoneyTransferred[cmd.to, cmd.amount]
end
```

- Messages are sent after the command's events are persisted. If the command is rejected or raises, nothing is sent
- Delivery is at-most-once. Messages are lost if the process dies right after persisting, so do integrations that must arrive in an event handler (`Rabes.subscribe`)
- You cannot wait for a reply inside a command handler (`Ref#call`)

### EventStore

Persists events. Appends use optimistic locking with an expected version; on a conflict, the shard reloads the state and handles the command again.

| Store | Use | Notes |
|-------|-----|-------|
| `Memory` | Tests | Stored in a Hash inside a Ractor |
| `Postgres` | Production | One connection per shard; conflicts detected by `UNIQUE(stream_id, position)` |

### Snapshots

As events accumulate, replaying all of them on every recovery (after passivation, a restart or rebalancing) gets expensive. Rabes saves the actor's state every `snapshot_every` events and, on recovery, replays only the events after it.

```ruby
class Ledger < Rabes::Aggregate
  snapshot_every 500    # a different interval for this class only (nil disables)
  snapshot_schema 2     # bump when the shape of state or the meaning of an event handler changes
end
```

- Only the latest snapshot is kept per stream. Events are never deleted
- Old snapshots with a different `snapshot_schema` are ignored and rebuilt by replaying events
- A snapshot holds the aggregate's instance variables. When restoring, `initialize` runs first, so instance variables added later keep their initial values
- In PostgreSQL, snapshots are stored in the `rabes_snapshots` table (created by `Postgres.create_schema`). State is saved with Marshal, so it must be Marshal-able

### Passivation

An actor's in-memory state is released after `passivate_after` seconds of idleness, or when a shard holds more than `max_actors_per_shard` actors. It is recovered from events on the next command.

```ruby
Rabes.system.passivate(BankAccount, "account-123")  # release explicitly
```

### Failure handling

| Level | Trigger | Behavior |
|-------|---------|----------|
| Actor | A handler raises (other than `Rabes::Rejected`) | Only that actor's state is discarded. Other actors on the same shard are unaffected |
| Shard | A shard Ractor dies | `Supervisor` restarts it (by default up to 3 times in 60 seconds). Actors are recovered as needed |

### EventBus

Calls handlers on a thread in the main Ractor after events are persisted. Handlers are also called for asynchronous commands (`Ref#tell`).

```ruby
Rabes.subscribe(SomeEvent) { |event, metadata| ... }
Rabes.subscribe_all { |event, metadata| ... }  # all events

# Wrap handler calls (rabes-rails wraps them in the Rails executor)
Rabes.event_bus.around_publish { |publish| SomeLock.synchronize { publish.call } }
```

- Delivery is at-most-once (see "Usage 4")
- If a handler raises, a warning is printed and the next handler runs

## Development

Start each from the repository root.

```bash
# Start PostgreSQL (Docker). Without it, the PostgreSQL specs are skipped and the rest still run
docker compose up -d

# rabes-core
cd rabes-core
bundle install
bundle exec rspec

# rabes-rails (boots a minimal Rails app to test the Railtie and generators)
cd rabes-rails
bundle install
bundle exec rspec

# sample app
cd examples/auction_house
bundle install
bin/rails db:setup
bin/rails test
```

### Demo scripts (rabes-core/examples)

Run with `cd rabes-core && ruby examples/<file>`. Only `postgres_demo.rb` needs PostgreSQL.

| File | What it shows |
|---|---|
| `bank_account.rb` | A basic aggregate (deposit, withdraw, rejecting insufficient funds, recovery) |
| `async_demo.rb` | Asynchronous commands and event handlers |
| `event_handler_demo.rb` | Handlers per event type and for all events |
| `passivation_demo.rb` | Releasing idle actors and recovering them from events |
| `supervisor_demo.rb` | Actor-level crashes and shard Ractor restarts |
| `transfer_demo.rb` | Messaging between actors (transfers between accounts) |
| `many_actors_demo.rb` | Memory and throughput with many actors on a few Ractors (number of actors as an argument) |
| `postgres_demo.rb` | The PostgreSQL EventStore, recovery and optimistic locking |

## Architecture

```
 BankAccount.ref(id)          ref (no Ractor)
        │ command
        ▼
┌──────────────────────────────────────────────┐
│ ActorSystem   crc32(stream_id) % shard_count │
└───────┬──────────────────────┬───────────────┘
        ▼                      ▼
┌────────────────┐     ┌────────────────┐
│ Shard (Ractor) │     │ Shard (Ractor) │  … one per core (watched by Supervisor)
│ actors = {     │     │ actors = {     │
│  id => aggr,   │     │  id => aggr,   │  ← aggregates are entries here
│  id => aggr }  │     │  id => aggr }  │
│ Journal        │     │ Journal        │
└───┬────────┬───┘     └───┬────────┬───┘
    │        │ append(expected_version)
    │        ▼             │        ▼
    │   ┌──────────────────────────────┐
    │   │ EventStore (PostgreSQL etc.) │
    │   └──────────────────────────────┘
    ▼ publish              ▼
┌─────────────────┐     ┌──────────────────────┐
│ EventPublisher  │────▶│  EventBus            │
│   (Port)        │     │  (Main Thread)       │
└─────────────────┘     └──────────────────────┘
```

### Using with Rails

```bash
rails generate rabes:install          # migrations (events / snapshots) and config/initializers/rabes.rb
rails db:migrate
rails generate rabes:aggregate Order  # app/aggregates/order.rb
```

Settings in `config.rabes` in `config/initializers/rabes.rb` (`shard_count` / `passivate_after` / `max_actors_per_shard` / `throughput` / `mailbox_capacity` / `snapshot_every` / `rebalance`) are passed to Rabes. The database connection comes from `database.yml`. To add only the snapshot table to an existing app, run `rails rabes:create_schema` (creates only missing tables).

```ruby
# config/initializers/rabes.rb
Rails.application.config.rabes = {
  shard_count: 4,
  snapshot_every: 100
}

Rabes.subscribe_all { |event, metadata| Projections.apply(event, metadata) }
```

What rabes-rails does for you:

- Calls event handlers inside the Rails executor (returns DB connections, excludes code reloading)
- In development, stops the ActorSystem before code is reloaded. It is recreated on the next command and actors are recovered from events (otherwise the first command fails against actors of the old classes left in the shards)

Things to keep in mind:

- Command and event handlers run inside a shard Ractor. Use only the command or event and the aggregate's own state; don't touch ActiveRecord or global state
- When a request or test waits for a read model to update, watch out for the query cache (the same SQL returns a cached result and seems never to change). Check inside `ActiveRecord::Base.uncached`
- Each process has its own shard Ractors. In Puma cluster mode, each worker has an independent ActorSystem
- Handle each aggregate in one process only: run a single Puma process, or set up a cluster (below). Otherwise optimistic locking still keeps conflicting events out, but a process with old state can reject commands that should be accepted
- PostgreSQL connections: `shard_count + 1` per process (`shard_count + 2` in a cluster)

### Several processes

With a cluster, Puma workers and servers share the aggregates. Commands from any process, including jobs and the console, reach the one process that owns the aggregate, and a process that stops hands its aggregates over without failing commands.

```bash
rails generate rabes:cluster   # migration, and plugin :rabes in config/puma.rb
rails db:migrate
```

```ruby
Rails.application.config.rabes = {
  cluster: { secret: Rails.application.credentials.rabes_secret }
}
```

Traffic between processes is authenticated but not encrypted, so keep it inside a private network. See the [documentation](https://ya-suzuki.github.io/rabes/en/concepts/cluster.html).

See [`examples/auction_house`](examples/auction_house) for a working app.

## Ractor constraints

- Only **shareable objects** can be passed between Ractors
  - numbers, Symbols, frozen Strings, `Data.define`
- Mutable objects cannot be shared → race conditions are prevented by design
- The `pg` gem is Ractor safe; `sqlite3` / `mysql2` are not

## License

MIT ([LICENSE](LICENSE))
