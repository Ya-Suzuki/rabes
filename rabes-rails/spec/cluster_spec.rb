# frozen_string_literal: true

require "puma"
require "puma/configuration"
require "puma/events"
require "puma/plugin"

RSpec.describe "Rabes cluster in Rails" do
  let(:server) { Rabes::Rails::ServerProcess }
  let(:config) { Rabes.configuration }
  let(:options) { Rabes::Rails.configuration.database_options }

  before do
    Rabes::EventStore::Postgres.create_schema(**options)
    Rabes::Cluster::Postgres.create_schema(**options)
    PG.connect(**options).tap { |db| db.exec("DELETE FROM rabes_nodes; UPDATE rabes_slots SET node_id = NULL") }.close
  rescue PG::Error => e
    skip "PostgreSQL is not available: #{e.class}"
  end

  after do
    server.stop
    Rabes.shutdown
    config.cluster = nil
  end

  def nodes = PG.connect(**options).then { |db| db.exec("SELECT COUNT(*) FROM rabes_nodes").getvalue(0, 0).to_i.tap { db.close } }

  def eventually
    limit = Time.now + 3
    sleep 0.02 until yield || Time.now > limit
    expect(yield).to be(true)
  end

  def enable = Rabes::Rails.apply(cluster: { secret: "test", host: "127.0.0.1" })

  it "keeps the ownership table in the Active Record database" do
    enable
    expect(config.cluster_options).to have_attributes(secret: "test", host: "127.0.0.1")
    expect(config.cluster_options.coordinator.options).to include(dbname: options[:dbname])
  end

  it "joins only in the server process, and leaves when it stops" do
    enable
    expect(Rabes.system).to be_a(Rabes::Cluster::RemoteSystem)
    expect(nodes).to eq(0)
    Rabes.shutdown

    server.start
    eventually { nodes == 1 }
    server.stop
    expect(nodes).to eq(0)
  end

  it "does nothing without the cluster setting" do
    server.start
    expect(nodes).to eq(0)
  end

  describe "the Puma plugin" do
    Launcher = Struct.new(:config, :options, :events)

    def start_plugin(workers)
      config = Puma::Configuration.new { |c| c.workers workers }
      config.clamp if config.respond_to?(:clamp)
      launcher = Launcher.new(config, { workers: workers }, Puma::Events.new)
      Puma::Plugins.find("rabes").new.start(launcher)
      launcher
    end

    it "joins in each worker after the fork, not in the master" do
      enable
      launcher = start_plugin(2)
      sleep 0.3
      expect(nodes).to eq(0)

      hooks = launcher.config.options
      hooks.all_of(:before_worker_boot).each { |hook| hook[:block].call(0) }
      eventually { nodes == 1 }
      hooks.all_of(:before_worker_shutdown).each { |hook| hook[:block].call(0) }
      expect(nodes).to eq(0)
    end

    it "leaves on SIGTERM in single mode, where Puma runs the hooks in a signal handler" do
      enable
      launcher = start_plugin(0)
      eventually { nodes == 1 }

      stopped = false
      previous = trap(:USR1) do
        launcher.events.fire(:after_stopped)
        stopped = true
      end
      Process.kill(:USR1, Process.pid)
      eventually { stopped }
      expect(nodes).to eq(0)
    ensure
      trap(:USR1, previous || "DEFAULT")
    end
  end
end
