# frozen_string_literal: true

require "rails/generators"
require "rails/generators/active_record"

module Rabes
  module Generators
    class ClusterGenerator < ::Rails::Generators::Base
      include ::Rails::Generators::Migration

      source_root File.expand_path("templates", __dir__)

      desc "Set up Rabes to run in several processes: create the migration and add the Puma plugin"

      def self.next_migration_number(dirname)
        ::ActiveRecord::Generators::Base.next_migration_number(dirname)
      end

      def create_migration_files
        migration_template("create_rabes_cluster.rb.erb", "db/migrate/create_rabes_cluster.rb")
      end

      def add_puma_plugin
        path = "config/puma.rb"
        return unless File.exist?(File.join(destination_root, path))

        append_to_file path, <<~RUBY

          # Join the Rabes cluster in each Puma process (see config/initializers/rabes.rb)
          plugin :rabes
        RUBY
      end

      def show_readme
        say ""
        say "Next steps:"
        say "  1. Run migrations: rails db:migrate"
        say "  2. Set a secret in config/initializers/rabes.rb:"
        say "       cluster: { secret: Rails.application.credentials.rabes_secret }"
        say ""
      end
    end
  end
end
