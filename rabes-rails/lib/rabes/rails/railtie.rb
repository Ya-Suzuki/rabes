# frozen_string_literal: true

module Rabes
  module Rails
    class Railtie < ::Rails::Railtie
      config.rabes = ActiveSupport::OrderedOptions.new

      # 設定の反映は after_initialize で行う。config/initializers/rabes.rb は
      # Railtieのinitializerより後に読まれるので、それより前に読むと反映されない。
      #
      # ここではコネクションもRactorも作らない。ActorSystem（シャードRactor）は
      # 最初のコマンドで起動するので、Pumaのクラスタモードでもfork後の各ワーカーが
      # 自分のシャードを持つ。cluster を設定していれば、Webサーバーのプロセスだけが
      # 起動後に裏で参加する（ServerProcess）。無ければ、1つの集約は1つのプロセスで扱う前提
      config.after_initialize do |app|
        settings = app.config.rabes

        if settings.fetch(:auto_configure, true)
          Rabes::Rails.apply(settings)

          ::Rails.logger&.info "[Rabes] EventStore configured (#{Rabes.configuration.shard_count} shards per process)"
        end

        # イベントハンドラ（読みモデルの更新など）はRabesのスレッドで呼ばれる。
        # executorで包み、DB接続の返却とコードの再読み込みとの排他をRailsに任せる
        Rabes.event_bus.around_publish { |publish| app.executor.wrap { publish.call } }

        # コードを再読み込みすると集約クラスは作り直されるが、シャードが持っている
        # アクターは古いクラスのまま残り、次のコマンドが必ず失敗する。再読み込みの前に
        # ActorSystemを止め、次のコマンドで作り直す（アクターの状態はイベントから戻る）
        app.reloader.before_class_unload { Rabes.shutdown }

        ServerProcess.app_ready
      end

      generators do
        require_relative "generators/rabes/install_generator"
        require_relative "generators/rabes/aggregate_generator"
        require_relative "generators/rabes/cluster_generator"
      end

      # スキーマ作成用のRakeタスク
      rake_tasks do
        namespace :rabes do
          desc "Create Rabes tables (events and snapshots) if they do not exist"
          task create_schema: :environment do
            options = Rabes::Rails.configuration.database_options
            Rabes::EventStore::Postgres.create_schema(**options)
            puts "Created rabes_events and rabes_snapshots tables"

            if Rabes.configuration.cluster
              Rabes::Cluster::Postgres.create_schema(**options)
              puts "Created rabes_nodes, rabes_slots and rabes_fences tables"
            end
          end

          desc "Show Rabes configuration"
          task info: :environment do
            config = Rabes.configuration
            database = Rabes::Rails.configuration.database_options

            puts "Rabes Configuration:"
            puts "  Database: #{database[:dbname]} (#{database[:host]})"
            Rabes::Rails::SETTINGS.each do |name|
              puts "  #{name}: #{config.public_send(name).inspect}"
            end
            puts "  cluster: #{config.cluster ? "on" : "off"}"
          end
        end
      end
    end
  end
end
