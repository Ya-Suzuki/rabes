# frozen_string_literal: true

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
  #   view                         => [スロットごとの担当 node_id | nil の配列, 参加者の数]
  #   claim(node_id, limit)        空きスロットを limit 個まで取り、取れた番号を返す
  #   release(node_id, slots)      スロットを空ける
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

    # マシンが休止していた時間も数える時計があれば使う（Linux）
    CLOCK = defined?(Process::CLOCK_BOOTTIME) ? Process::CLOCK_BOOTTIME : Process::CLOCK_MONOTONIC

    module_function

    def slot(stream_id) = Zlib.crc32(stream_id) % SLOTS

    def now = Process.clock_gettime(CLOCK)

    autoload :Postgres, File.expand_path("cluster/postgres", __dir__)
  end
end

require_relative "cluster/membership"
