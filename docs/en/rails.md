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
- [Handle each aggregate in one process](concepts/persistence.html#one-aggregate-one-process). Either run Puma as a single process (do not set `WEB_CONCURRENCY` to 2 or more) or set up [several processes](#running-several-processes)
- With a single process, do not send commands from jobs, rake tasks or the console to aggregates the running app is using
- Each process opens `shard_count + 1` PostgreSQL connections (`shard_count + 2` in a cluster, one or two if it only sends commands), on top of Active Record's pool

## Running several processes

Use this to add Puma workers or servers (from 0.3.0). Each aggregate is then handled by exactly one of the processes. [Running several processes](concepts/cluster.html) explains how it works.

```bash
bin/rails generate rabes:cluster   # migration, and plugin :rabes in config/puma.rb
bin/rails db:migrate
```

```ruby
# config/initializers/rabes.rb
Rails.application.config.rabes = {
  cluster: {
    secret: Rails.application.credentials.rabes_secret, # the same in every process
    port: 7400..7409                                    # ports to listen on; a free one is used
  }
}
```

| Process | Role |
|---|---|
| Puma with `plugin :rabes` | Joins after boot, owns aggregates, and hands them over when it stops. In cluster mode each worker joins |
| Jobs, rake tasks, the console | Own nothing and only send commands |

Rails does not wait for this while booting. It starts even if the database is unreachable, and joins once it can connect.

If no Puma process is running, commands from a rake task fail with `NotOwner`. Scripts that run on their own, such as `db/seeds.rb`, can own the aggregates while they run:

```ruby
Rabes.join_cluster do
  Auction.ref(id).call(Auction::Open[...])
end
```

### Settings

| Key in `cluster` | Default | Meaning |
|---|---|---|
| `secret` | (required) | The key processes check when they connect |
| `port` | any free port | A number or a range. Make it wider than the number of Puma processes on the server, or twice that if old and new ones overlap in a deploy |
| `host` | the private IP | The address announced to other processes |
| `bind_host` / `bind_port` | same as `host` / `port` | Where to listen, if that differs from the announced address |
| `wait` | 5 | Seconds a command waits while ownership changes |

- **Firewall**: on AWS, allow these ports only within the same security group
- **Docker port mapping**: set `host` and `port` to what is visible from outside the container, `bind_host: "0.0.0.0"`, and `bind_port` to the port inside. Not needed when a container has its own IP, as in the `awsvpc` mode of ECS
- **Development and test**: it is off unless `cluster` is set. To turn it on in production only, write `cluster: Rails.env.production? && { ... }`
- **Puma's `fork_worker`** is not supported

## Things to watch

{: .warning }
Aggregate handlers run inside a shard Ractor. Do not touch Active Record or global state there; use only the command or event and the aggregate's own state.

- **Put aggregates in `app/aggregates/`**, and define their commands and events with `Data.define` inside the class
- **Mind the query cache when waiting for read models**: inside requests and tests, the same SQL returns a cached result and appears never to change. Check inside `ActiveRecord::Base.uncached { ... }`
- **Tests do not roll events back**: Rabes writes events on its own connections, so transactional tests do not remove them. Empty the tables per test, as the sample app's `test/test_helper.rb` does

For a working app, see the [sample app](sample-app.html).
