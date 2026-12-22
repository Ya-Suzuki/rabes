# frozen_string_literal: true

require_relative "lib/rabes/rails/version"

Gem::Specification.new do |spec|
  spec.name = "rabes-rails"
  spec.version = Rabes::Rails::VERSION
  spec.authors = ["Ya-Suzuki"]
  spec.email = ["32971744+Ya-Suzuki@users.noreply.github.com"]

  spec.summary = "Rails integration for Rabes"
  spec.description = "Rails integration for Rabes - Ractor-based Actor Event Sourcing. Provides generators, Railtie, and ActiveRecord configuration bridging."
  spec.homepage = "https://ya-suzuki.github.io/rabes/"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 4.0.0"

  spec.metadata = {
    "source_code_uri" => "https://github.com/Ya-Suzuki/rabes",
    "changelog_uri" => "https://github.com/Ya-Suzuki/rabes/blob/main/CHANGELOG.md",
    "bug_tracker_uri" => "https://github.com/Ya-Suzuki/rabes/issues",
    "rubygems_mfa_required" => "true"
  }

  spec.files = Dir.chdir(__dir__) do
    Dir["lib/**/*", "LICENSE", "README.md"]
  end

  spec.require_paths = ["lib"]

  spec.add_dependency "rabes", "~> 0.3"
  spec.add_dependency "rails", ">= 7.0"
  spec.add_dependency "pg", "~> 1.5"
end
