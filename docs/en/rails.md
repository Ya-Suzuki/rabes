---
title: Using with Rails
nav_order: 4
---

# Using with Rails
{: .no_toc }

1. TOC
{:toc}

## Setup

```ruby
# Gemfile
gem "rabes"
gem "rabes-rails"
```

```bash
bin/rails generate rabes:install          # migrations (events / snapshots) and config/initializers/rabes.rb
bin/rails db:migrate
bin/rails generate rabes:aggregate Order  # app/aggregates/order.rb
```

The connection comes from `database.yml`. To add only the tables to an existing app, run `bin/rails rabes:create_schema` (it creates missing tables only); `bin/rails rabes:info` shows the current settings.

## Configuration

```ruby
# config/initializers/rabes.rb
Rails.application.config.rabes = {
  shard_count: 4,
  snapshot_every: 100,
  database_config_name: :primary, # which database.yml entry to use
  auto_configure: true            # set to false to call Rabes.configure yourself
}

# Project events into read models
Rabes.subscribe_all { |event, metadata| Projections.apply(event, metadata) }
```

`shard_count`, `passivate_after`, `max_actors_per_shard`, `throughput`, `mailbox_capacity`, `snapshot_every` and `rebalance` in `config.rabes` are passed to Rabes. Their meaning is in the table in [Get started](getting-started.html#configure).

## What rabes-rails does for you

| What | How |
|---|---|
| Settings | Applied after `config/initializers` has run (`after_initialize`) |
| Executor | Event handlers run inside the Rails executor, so Rails returns database connections and coordinates with code reloading |
| Code reloading | In development, the actor system is stopped before a reload. The next command starts it again and actors recover from their events |

Without the reload handling, shards keep actors of the old classes, commands of the new classes reach them, and the first command after every reload fails.

## In production

- Each process has its own shard Ractors. In Puma's cluster mode every worker gets an independent actor system (it starts on the first command, so after the fork)
- [Handle each aggregate in one process](concepts/persistence.html#one-aggregate-one-process). The simplest way is to run Puma as a single process (do not set `WEB_CONCURRENCY` to 2 or more). Shards still handle commands on several cores, but Rails work such as rendering is limited to one core
- Jobs, rake tasks and the console are separate processes. Do not send commands from them to aggregates the running app is using
- Each process opens `shard_count + 1` PostgreSQL connections, on top of Active Record's pool

## Things to watch

{: .warning }
Aggregate handlers run inside a shard Ractor. Do not touch Active Record or global state there; use only the command or event and the aggregate's own state.

- **Put aggregates in `app/aggregates/`**, and define their commands and events with `Data.define` inside the class
- **Mind the query cache when waiting for read models**: inside requests and tests, the same SQL returns a cached result and appears never to change. Check inside `ActiveRecord::Base.uncached { ... }`
- **Tests do not roll events back**: Rabes writes events on its own connections, so transactional tests do not remove them. Empty the tables per test, as the sample app's `test/test_helper.rb` does

For a working app, see the [sample app](sample-app.html).
