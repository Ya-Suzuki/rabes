# frozen_string_literal: true

require "rails/generators"
require "rails/generators/active_record"

module Rabes
  module Generators
    class InstallGenerator < ::Rails::Generators::Base
      include ::Rails::Generators::Migration

      source_root File.expand_path("templates", __dir__)

      desc "Install Rabes: create migration and initializer"

      def self.next_migration_number(dirname)
        ::ActiveRecord::Generators::Base.next_migration_number(dirname)
      end

      # create_migration という名前にすると、migration_template が内部で呼ぶ
      # Rails::Generators::Migration#create_migration を上書きしてしまう
      def create_migration_files
        migration_template(
          "create_rabes_events.rb.erb",
          "db/migrate/create_rabes_events.rb"
        )
        migration_template(
          "create_rabes_snapshots.rb.erb",
          "db/migrate/create_rabes_snapshots.rb"
        )
      end

      def create_initializer
        template(
          "rabes.rb.erb",
          "config/initializers/rabes.rb"
        )
      end

      def show_readme
        say ""
        say "Rabes installed successfully!", :green
        say ""
        say "Next steps:"
        say "  1. Run migrations: rails db:migrate"
        say "  2. Define your aggregates in app/aggregates/"
        say "  3. Subscribe to events in config/initializers/rabes.rb"
        say ""
      end
    end
  end
end
