# rakka-rails

Rails integration for [Rakka](https://rubygems.org/gems/rakka) — Ractor-based Actor Event Sourcing for Ruby 4.0+.

It provides a Railtie (settings from `config.rakka`, connection settings from `database.yml`,
event handlers wrapped in the Rails executor, shutdown before code reloading) and generators.

- Documentation: https://ya-suzuki.github.io/rakka/en/rails.html (日本語: https://ya-suzuki.github.io/rakka/rails.html)
- Source: https://github.com/Ya-Suzuki/rakka

## Install

```ruby
# Gemfile
gem "rakka-rails"
```

```bash
bin/rails generate rakka:install          # migrations (events / snapshots) and config/initializers/rakka.rb
bin/rails db:migrate
bin/rails generate rakka:aggregate Order  # app/aggregates/order.rb
```

Requires PostgreSQL (`pg`); `sqlite3` and `mysql2` cannot be used from Ractors.

## License

MIT
