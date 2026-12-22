---
title: Persistence and recovery
parent: How it works
nav_order: 4
---

# Persistence and recovery
{: .no_toc }

1. TOC
{:toc}

## Event stores and journals

The event store is where events are kept. Each shard Ractor gets its own journal from the store (for PostgreSQL, one connection) and reads and writes through it.

| Store | Use | Notes |
|---|---|---|
| `Memory` | Tests | Keeps events in a Hash inside a Ractor |
| `Postgres` | Production | One connection per shard (`shard_count + 1` per process) |

## Optimistic locking

Every append carries an expectation: "this stream is at version N". In PostgreSQL, `UNIQUE(stream_id, position)` detects a mismatch.

On a mismatch (another process wrote first), the shard drops the in-memory state, rebuilds it from the latest events and decides the command again (up to three times). Conflicting events are never saved.

{: .warning }
Optimistic locking is essential and cannot be turned off. Even if each aggregate normally lives in one place, two copies can exist for a moment, for example during a deploy, and only the lock protects the events then. But it only stops conflicting events from being saved, so handle each aggregate in one process only.

## One aggregate, one process

Within a process, an aggregate lives in exactly one shard. Across processes there is no such guarantee: if two processes send commands to the same aggregate, each builds its own state in memory.

Optimistic locking only works when events are saved. A rejection saves nothing, so a process that has not seen events written elsewhere can decide on old state and reject a command that should be accepted. This lasts until that aggregate next tries to save or leaves memory.

Check that an aggregate cannot end up in several processes when:

- Puma has two or more workers, or you run two or more servers
- Other processes, such as jobs or rake tasks, also send commands
- Old and new processes overlap during a deploy

The simplest setup is to accept commands in one process. Shards still handle them in parallel on several cores. If you need several processes, route commands so that the same ID always reaches the same process. Rabes cannot place aggregates across processes yet (what Akka calls Cluster Sharding).

## Snapshots

As events pile up, replaying all of them on every recovery gets slow. Rabes saves the state every `snapshot_every` events (100 by default) and replays only the events after the latest snapshot. Recovering a 10,000-event stream from PostgreSQL went from about 28 ms to 0.3 ms.

```ruby
class Ledger < Rabes::Aggregate
  snapshot_every 500    # a different interval for this class (nil disables)
  snapshot_schema 2     # bump when the state shape or an event handler changes
end
```

- Only the latest snapshot per stream is kept. Events are never deleted
- Snapshots with a different `snapshot_schema` are ignored and the state is rebuilt from events
- Treat snapshots as a disposable cache: a failed save only warns, and an unreadable one counts as missing
- PostgreSQL stores them in `rabes_snapshots` with Marshal, so state must be marshalable

{: .warning }
Bump `snapshot_schema` whenever a change alters what an event handler produces. Otherwise actors recover from state built with the old meaning.

## Passivation

An actor is released from memory after `passivate_after` idle seconds, or when its shard holds more than `max_actors_per_shard`. The next command rebuilds it from the snapshot and events.

```ruby
Rabes.system.passivate(BankAccount, "account-123") # release it now
```
