---
title: Running several processes
parent: How it works
nav_order: 6
---

# Running several processes
{: .no_toc }

1. TOC
{:toc}

Available from 0.3.0. Several processes and servers share the aggregates, and each aggregate is handled by exactly one process. This is what Akka calls Cluster Sharding. Nothing changes if you do not turn it on.

To set it up in Rails, see [Using with Rails](../rails.html#running-several-processes).

## Placement

```
stream_id ──computed──> slot (256) ──ownership table──> process ──> shard
```

A slot is a group of aggregates that moves together, chosen by `crc32(stream_id) % 256`. A PostgreSQL table records which process owns each slot, and every process keeps a copy in memory.

`Auction.ref(id).call(cmd)` runs locally if this process is the owner. Otherwise it goes to the owner over TCP and waits for the result. The return value and rejections are the same either way.

The database is used once every two seconds and when ownership changes. Commands need no extra reads or writes.

## When ownership changes

| When | What happens |
|---|---|
| A process joins | Processes that own too many slots hand some over |
| A process stops normally (a deploy) | It hands over everything first. Waiting commands move to the new owner, so none fail |
| A process dies or stops responding | Another process takes over in about 10 to 12 seconds |
| The database is unreachable | The process stops handling commands after 8 seconds |

State is not moved; the new owner rebuilds it from events.

Takeover is not immediate because nobody outside can tell a dead process from a slow one. The new owner first cuts every database connection of the old one, so a late write cannot slip in.

## What a command returns

| When | Result of `call` |
|---|---|
| Ownership is changing | Waits up to 5 seconds (`wait`) and sends it to the new owner |
| Still no owner after that | `NotOwner`. The command was not processed |
| The owner could not be reached in that time | `ShardUnavailable`. The command was not processed |
| The owner died after the command was sent | `ShardUnavailable`. **It may or may not have been processed**, so it is not sent again |

`tell` keeps its order when ownership changes in a planned way. Messages can be lost when a process dies.

## Things to know

- **Event handlers run in the owner process**, which may not be the one that sent the command
- **Commands travel as JSON**: numbers, strings, symbols, arrays, hashes, `Data`, `Time`, `Date`, `BigDecimal` and `Rational` keep their types
- **Use it inside a trusted network**: connections check a shared secret but are not encrypted. It is meant for processes in one VPC, not across regions
- **Connect to PostgreSQL directly**: Rabes uses per-connection locks, so PgBouncer in transaction mode and RDS Proxy do not work
- **Deploy new events in two steps**: old and new code run together for a while. First ship code that can read the event, then code that writes it
- **`ActorSystem#peek` works only in the owner process**

## Without Rails

```ruby
Rabes::EventStore::Postgres.create_schema(**options)
Rabes::Cluster::Postgres.create_schema(**options)

Rabes.configure do |c|
  c.event_store = Rabes::EventStore::Postgres.new(**options)
  c.cluster = { secret: ENV.fetch("RABES_SECRET"),
                coordinator: Rabes::Cluster::Postgres.connector(**options) }
end

Rabes.join_cluster    # let this process own aggregates (call it after forking)
Rabes.leave_cluster   # hand everything over and leave (call it before exiting)
```

A process that does not call `join_cluster` owns nothing and only sends commands.
