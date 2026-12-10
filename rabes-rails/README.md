# rabes-rails

Rails integration for [Rabes](https://rubygems.org/gems/rabes) — Ractor-based Actor Event Sourcing for Ruby 4.0+.

It provides a Railtie (settings from `config.rabes`, connection settings from `database.yml`,
event handlers wrapped in the Rails executor, shutdown before code reloading) and generators.

- Documentation: https://ya-suzuki.github.io/rabes/en/rails.html (日本語: https://ya-suzuki.github.io/rabes/rails.html)
- Source: https://github.com/Ya-Suzuki/rabes

## Install

```ruby
# Gemfile
gem "rabes-rails"
```

```bash
bin/rails generate rabes:install          # migrations (events / snapshots) and config/initializers/rabes.rb
bin/rails db:migrate
bin/rails generate rabes:aggregate Order  # app/aggregates/order.rb
```

Requires PostgreSQL (`pg`); `sqlite3` and `mysql2` cannot be used from Ractors.

## License

MIT
