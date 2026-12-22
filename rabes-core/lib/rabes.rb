# frozen_string_literal: true

require "etc"
require_relative "rabes/version"

module Rabes
  class Error < StandardError; end

  # 期待したバージョンとストリームの実バージョンが食い違った（他のライターが先に書いた）
  class ConcurrencyError < Error; end

  # コマンドやイベントのハンドラが例外を投げた（Rejected 以外）。集約のメモリ上の状態は
  # 破棄済みで、次のコマンドでイベントから再構築される
  class ActorCrashed < Error; end

  # 集約がそのコマンドのハンドラを持っていない
  class UnknownCommand < Error; end

  # 集約がそのイベントのハンドラを持っていない
  class UnknownEvent < Error; end

  # 集約がコマンドを拒否した。業務上の理由で断るときは、これのサブクラスを
  # コマンドハンドラで raise する。呼び出し側（Ref#call）にはそのまま上がる
  #
  #   class InsufficientFunds < Rabes::Rejected; end
  #   raise InsufficientFunds, "balance is #{@balance}" if @balance < cmd.amount
  class Rejected < Error; end

  # アクターのメールボックスが上限（mailbox_capacity）に達していて、メッセージを
  # 受け付けなかった。処理が追いついていないので、送り手は待つか諦める
  class MailboxFull < Error; end

  # シャードRactorが落ちた、または停止している
  class ShardUnavailable < Error; end

  # クラスタで、このノードは集約の担当ではない（担当が替わった、期限が切れた、など）。
  # コマンドは処理されていない
  class NotOwner < Error; end

  # このノードはイベントストアから締め出された。古い担当の書き込みを止めるためのもの
  class Fenced < Error; end

  class Configuration
    attr_accessor :event_store

    # ActorSystem settings
    attr_writer :shard_count, :passivate_after, :max_actors_per_shard, :throughput,
                :mailbox_capacity

    # PostgreSQL EventStore settings
    attr_writer :postgres_host, :postgres_port,
                :postgres_database, :postgres_user, :postgres_password

    # シャードRactorの数。アクター数とは無関係で、並列度（≒コア数）を決める
    def shard_count
      @shard_count || ENV.fetch("RABES_SHARD_COUNT", Etc.nprocessors).to_i
    end

    # この秒数コマンドが来なかったアクターをメモリから解放する
    def passivate_after
      @passivate_after || ENV.fetch("RABES_PASSIVATE_AFTER", 300).to_f
    end

    # 1シャードがメモリに保持するアクター数の上限（超えたらLRUで解放）
    def max_actors_per_shard
      @max_actors_per_shard || ENV.fetch("RABES_MAX_ACTORS_PER_SHARD", 10_000).to_i
    end

    # 1つのアクターを続けて処理するメッセージ数。これを超えると、メッセージを持つ
    # 他のアクターに順番を譲る（小さいほど公平、大きいほど切り替えが減る）
    def throughput
      @throughput || ENV.fetch("RABES_THROUGHPUT", 5).to_i
    end

    # 1アクターのメールボックスに溜められるメッセージ数。超えた分は受け付けず
    # MailboxFull になる。nil（デフォルト）は無制限
    def mailbox_capacity
      @mailbox_capacity || ENV["RABES_MAILBOX_CAPACITY"]&.to_i
    end

    # 何イベントごとにアクターの状態のスナップショットを保存するか（デフォルト100）。
    # false で保存しない。クラスごとに Aggregate.snapshot_every で上書きできる
    attr_writer :snapshot_every

    def snapshot_every
      return nil if @snapshot_every == false

      @snapshot_every || ENV.fetch("RABES_SNAPSHOT_EVERY", 100).to_i
    end

    # 負荷が偏ったとき、溜まっているアクターを空いているシャードへ移すか（デフォルトtrue）。
    # いつ・どれを移すかは実測値から自動で決まるので、調整用の設定は無い
    attr_writer :rebalance

    def rebalance
      @rebalance.nil? ? ENV.fetch("RABES_REBALANCE", "true") != "false" : @rebalance
    end

    # 複数のプロセスで集約を分担する。Cluster::Options の項目をHashで渡す（secret は必須）。
    # nil（デフォルト）なら、このプロセスだけで全部の集約を扱う
    attr_accessor :cluster

    def cluster_options
      return unless cluster

      Cluster::Options.new(**{ coordinator: cluster[:coordinator] || Cluster::Postgres.connector }.merge(cluster))
    end

    def postgres_host
      @postgres_host || ENV.fetch("RABES_POSTGRES_HOST", "localhost")
    end

    def postgres_port
      @postgres_port || ENV.fetch("RABES_POSTGRES_PORT", 5432).to_i
    end

    def postgres_database
      @postgres_database || ENV.fetch("RABES_POSTGRES_DATABASE", "rabes_development")
    end

    def postgres_user
      @postgres_user || ENV.fetch("RABES_POSTGRES_USER", "rabes")
    end

    def postgres_password
      @postgres_password || ENV.fetch("RABES_POSTGRES_PASSWORD", "rabes")
    end

    def postgres_options
      {
        host: postgres_host,
        port: postgres_port,
        dbname: postgres_database,
        user: postgres_user,
        password: postgres_password
      }
    end
  end

  class << self
    def configuration
      @configuration ||= Configuration.new
    end

    def configure
      yield(configuration)
    end

    def event_store
      configuration.event_store || raise("Rabes.event_store is not configured")
    end

    # デフォルトのActorSystem。初回利用時に起動する（fork後に使い始めれば
    # 各プロセスが自分のシャードRactorを持つ）。event_storeが差し替えられたら作り直す
    def system
      SYSTEM_LOCK.synchronize do
        store = event_store
        if @system && !@system.event_store.equal?(store)
          @system.stop
          @system = nil
        end

        @system ||= start_system(store)
      end
    end

    # クラスタで、このプロセスを集約の担当にする（コマンドを受ける側）。Webサーバーなど、
    # 動き続けるプロセスで、forkの後に呼ぶ。呼ばないプロセスはコマンドを送るだけになる。
    # ブロックを渡すと、終わったときに担当を譲って抜ける
    def join_cluster
      @cluster_member = true
      return system unless block_given?

      begin
        system
        yield
      ensure
        leave_cluster
      end
    end

    # 担当を他のプロセスに譲って抜ける
    def leave_cluster
      @cluster_member = false
      shutdown
    end

    def shutdown
      SYSTEM_LOCK.synchronize do
        @system&.stop
        @system = nil
      end
    end

    private

    def start_system(store)
      cluster = configuration.cluster_options
      return Cluster::RemoteSystem.new(cluster, event_store: store) if cluster && !@cluster_member

      ActorSystem.new(
        event_store: store,
        shard_count: configuration.shard_count,
        passivate_after: configuration.passivate_after,
        max_actors_per_shard: configuration.max_actors_per_shard,
        throughput: configuration.throughput,
        mailbox_capacity: configuration.mailbox_capacity,
        snapshot_every: configuration.snapshot_every,
        rebalance: configuration.rebalance,
        cluster: cluster
      )
    end
  end

  SYSTEM_LOCK = Mutex.new
  private_constant :SYSTEM_LOCK
end

require_relative "rabes/event_store/base"
require_relative "rabes/event_store/memory"
require_relative "rabes/event_bus"
require_relative "rabes/event_publisher"
require_relative "rabes/supervisor"
require_relative "rabes/cluster"
require_relative "rabes/reply"
require_relative "rabes/shard"
require_relative "rabes/actor_system"
require_relative "rabes/aggregate"
require_relative "rabes/ref"

module Rabes
  module EventStore
    # pg gem は PostgreSQL を使うときだけ必要
    autoload :Postgres, File.expand_path("rabes/event_store/postgres", __dir__)
  end
end
