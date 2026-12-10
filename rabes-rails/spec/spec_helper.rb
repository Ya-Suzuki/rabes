# frozen_string_literal: true

ENV["RAILS_ENV"] = "test"
ENV["DATABASE_URL"] ||= "postgres://rabes:rabes@localhost:5432/rabes_development"

require "tmpdir"
require "logger"
require "rails"
require "active_record/railtie"
require "rabes-rails"

# config/initializers/rabes.rb がある最小のRailsアプリ
module Dummy
  ROOT = Dir.mktmpdir("rabes-rails-dummy")
  FileUtils.mkdir_p(File.join(ROOT, "config/initializers"))
  File.write(File.join(ROOT, "config/initializers/rabes.rb"), <<~RUBY)
    Rails.application.config.rabes = {
      shard_count: 2,
      throughput: 7,
      mailbox_capacity: 50,
      snapshot_every: false,
      rebalance: false
    }
  RUBY

  class Application < ::Rails::Application
    config.root = ROOT
    config.eager_load = false
    config.logger = Logger.new(nil)
  end
end

Dummy::Application.initialize!

RSpec.configure do |config|
  config.after(:suite) do
    Rabes.shutdown
    FileUtils.rm_rf(Dummy::ROOT)
  end
end
