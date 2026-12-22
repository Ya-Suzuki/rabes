# frozen_string_literal: true

require "socket"
require "zlib"

module Rabes
  # 複数のプロセス（ノード）で集約を分担する。設計は design/cluster-sharding.md。
  #
  # 集約は stream_id から計算で決まるスロットに属し、スロットごとに担当のノードが1つある。
  # 誰が担当かを決める部分（コーディネータ）は差し替えられる。Cluster::Postgres を参照。
  #
  # コーディネータのインターフェース。shareable で、connect がセッションを返す:
  #
  #   join(node_id, address, ttl)  参加する
  #   renew(node_id, ttl)          期限を延ばす。もう参加者でなければ false
  #   dead_nodes                   期限切れのノードを参加者から外し、スロットを持ったまま
  #                                居なくなったノードの一覧を返す
  #   forget(node_id)              居なくなったノードのスロットを空ける（締め出した後に呼ぶ）
  #   view                         => [スロットごとの担当 node_id | nil の配列,
  #                                    { 参加者の node_id => address }, 抜ける途中の node_id の配列]
  #   claim(node_id, limit)        空きスロットを limit 個まで取り、取れた番号を返す
  #   hand_over(node_id, slots, to)  スロットを別の参加者に渡す
  #   retire(node_id)              抜ける途中だと知らせる（スロットを渡されなくなる）
  #   leave(node_id)               スロットを全部空けて抜ける
  #   reconnect / close
  #
  # イベントストアの connector には、古い担当の書き込みを止める次の2つが要る:
  #
  #   connect(node_id)  そのノードの Journal。締め出されていたら Fenced
  #   evict(node_id)    そのノードの Journal を締め出す。戻った後は1件も書かれない
  module Cluster
    # スロットの数。全ノードで同じでなければならないので、設定にはしない
    SLOTS = 256

    # beat: 期限を延ばす間隔、ttl: 他のノードが引き取るまでの時間、
    # valid: 自分が担当だとみなす時間（ttl より短くして、必ず自分が先に止まる）
    Timing = Data.define(:beat, :ttl, :valid)
    TIMING = Timing.new(beat: 2.0, ttl: 10.0, valid: 8.0)

    # ノードが今持っている担当。slots は SLOTS 個の true / false。
    # generation は渡すたびに増え、シャードが受け取ったことの確認に使う
    Lease = Data.define(:node_id, :generation, :deadline, :slots)

    # coordinator: 誰が担当かを決めるもの（Cluster::Postgres.connector など）
    # secret: ノード同士が確かめ合う鍵。全ノードで同じにする
    # host / port: 他のノードから届くアドレス（既定は自動）。port は番号か範囲（7400..7409 なら
    #   空いているものを使う）。0 は空いている番号
    # bind_host / bind_port: 待ち受けるアドレスが host / port と違うとき（Dockerのポート変換など）
    # wait: 担当が替わる途中のコマンドを、この秒数まで待つ
    Options = Data.define(:coordinator, :secret, :host, :port, :bind_host, :bind_port, :timing, :wait) do
      def initialize(coordinator:, secret:, host: Cluster.local_host, port: 0, bind_host: nil, bind_port: nil,
                     timing: TIMING, wait: 5.0)
        raise ArgumentError, "cluster secret must not be empty" if secret.to_s.empty?
        raise ArgumentError, "port must be a number when bind_port is set" if bind_port && !port.is_a?(Integer)

        super
      end

      def inspect = "#<#{self.class.name} #{host}:#{port}>" # 鍵をログに出さない
    end

    # マシンが休止していた時間も数える時計があれば使う（Linux）
    CLOCK = defined?(Process::CLOCK_BOOTTIME) ? Process::CLOCK_BOOTTIME : Process::CLOCK_MONOTONIC

    module_function

    def slot(stream_id) = Zlib.crc32(stream_id) % SLOTS

    def now = Process.clock_gettime(CLOCK)

    def local_host
      addresses = Socket.ip_address_list.select(&:ipv4?).reject(&:ipv4_loopback?)
      (addresses.find(&:ipv4_private?) || addresses.first)&.ip_address || "127.0.0.1"
    end

    autoload :Postgres, File.expand_path("cluster/postgres", __dir__)
  end
end

require_relative "cluster/membership"
require_relative "cluster/codec"
require_relative "cluster/connection"
require_relative "cluster/client"
require_relative "cluster/server"
require_relative "cluster/router"
require_relative "cluster/remote_system"
