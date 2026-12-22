# frozen_string_literal: true

# クラスタの試験。複数のプロセスから同じ集約に送り続けながら、プロセスを落とす・止める・
# DB の接続を切る、を繰り返し、次の3つが一度も起きないことを確かめる。
#
#   - 受け付けたと返したイベントが消える
#   - 1回送ったコマンドが2回処理される
#   - 古い状態で判断して、受け付けられるコマンドを拒否する
#
#   ruby spec/cluster/chaos.rb            # SECONDS=20 NODES=3 で変えられる
#   ruby spec/cluster/chaos.rb deploy     # 正常な停止と起動だけを繰り返す。失敗も0件のはず
#
# 誤った拒否の見つけ方: 送る直前にストアのイベント数 n を読み、「n 件以上あるはず」という
# コマンド（AtLeast）を送る。最新の状態で判断していれば、拒否されることはない。

require "tmpdir"
require_relative "../../lib/rabes"

class Ledger < Rabes::Aggregate
  Add = Data.define
  AtLeast = Data.define(:count)
  Added = Data.define

  class Stale < Rabes::Rejected; end

  def initialize = @count = 0

  command(Add) { apply Added[] }
  command(AtLeast) { |cmd| raise Stale, "#{@count} < #{cmd.count}" if @count < cmd.count }
  on(Added) { @count += 1 }
end

SECONDS = Float(ENV.fetch("SECONDS", 20))
NODES = Integer(ENV.fetch("NODES", 3))
TIMING = Rabes::Cluster::Timing.new(beat: 0.1, ttl: 1.0, valid: 0.7)
CLUSTER = Rabes::Cluster::Options.new(coordinator: Rabes::Cluster::Postgres.connector, secret: "chaos",
                                      host: "127.0.0.1", timing: TIMING)
OPTIONS = Rabes.configuration.postgres_options
IDS = Array.new(60) { |i| "#{Process.pid}-#{i}" }

DEPLOY = ARGV.first == "deploy"

def node(log_path)
  finished = false
  trap(:TERM) { finished = true }
  $stderr.reopen("#{log_path}.err", "a")
  log = File.open(log_path, "a")
  system = Rabes::ActorSystem.new(event_store: Rabes::EventStore::Postgres.new, shard_count: 2,
                                  cluster: CLUSTER)
  threads = Array.new(4) do
    Thread.new do
      db = PG.connect(**OPTIONS)
      loop do
        break if finished

        id = IDS.sample
        ref = Ledger.ref(id, system: system)
        size = db.exec_params("SELECT COUNT(*) FROM rabes_events WHERE stream_id = $1", ["Ledger-#{id}"]).getvalue(0, 0).to_i
        ref.call(Ledger::AtLeast[size])
        log.syswrite("sent #{id}\n")
        ref.call(Ledger::Add[])
        log.syswrite("added #{id}\n")
      rescue Ledger::Stale => e
        log.syswrite("STALE #{id} #{e.message}\n")
      rescue Rabes::NotOwner
        log.syswrite("not_owner\n")
      rescue Rabes::Error => e
        log.syswrite("error #{e.class}\n")
      rescue PG::Error
        sleep 0.05
        db.reset rescue nil # rubocop:disable Style/RescueModifier
      end
    end
  end
  threads.each(&:join)
  # 自分は送り終えた後、他のノードから届くコマンドを受けながら止まる（Pumaの停止と同じ）
  system.stop
end

Rabes::EventStore::Postgres.create_schema(**OPTIONS)
Rabes::Cluster::Postgres.create_schema
db = PG.connect(**OPTIONS)
db.exec("DELETE FROM rabes_nodes; UPDATE rabes_slots SET node_id = NULL")

Dir.mktmpdir do |dir|
  spawn_node = lambda do |i|
    fork do
      node(File.join(dir, "node#{i}.log"))
      exit!(0) # 親から受け継いだDBの接続を閉じない
    end
  end
  pids = Array.new(NODES) { |i| spawn_node.call(i) }
  chaos = Hash.new(0)
  finish = Process.clock_gettime(Process::CLOCK_MONOTONIC) + SECONDS

  sleep 1.5
  while Process.clock_gettime(Process::CLOCK_MONOTONIC) < finish
    i = rand(NODES)
    action = DEPLOY ? :restart : %i[kill pause pause disconnect].sample
    chaos[action] += 1
    case action
    when :restart
      Process.kill(:TERM, pids[i])
      Process.wait(pids[i])
      pids[i] = spawn_node.call(i)
    when :kill
      Process.kill(:KILL, pids[i])
      Process.wait(pids[i])
      pids[i] = spawn_node.call(i)
    when :pause
      Process.kill(:STOP, pids[i])
      sleep rand(0.2..2.0)
      Process.kill(:CONT, pids[i])
    when :disconnect
      db.exec("SELECT pg_terminate_backend(pid) FROM pg_stat_activity
               WHERE datname = current_database() AND pid <> pg_backend_pid() AND random() < 0.5")
    end
    sleep rand(0.1..0.6)
  end
  pids.each { |pid| Process.kill(DEPLOY ? :TERM : :KILL, pid) }
  pids.each { |pid| Process.wait(pid) }
  sleep 0.2 # 送信済みのINSERTが終わるのを待つ

  lines = Dir[File.join(dir, "*.log")].flat_map { |path| File.readlines(path, chomp: true) }
  added = lines.grep(/\Aadded /).tally
  stored = db.exec_params("SELECT stream_id, COUNT(*) AS n, MAX(position) + 1 AS top FROM rabes_events
                           WHERE stream_id LIKE $1 GROUP BY 1", ["Ledger-#{Process.pid}-%"])
             .to_h { |row| [row["stream_id"].delete_prefix("Ledger-"), [row["n"].to_i, row["top"].to_i]] }
  lost = added.count { |line, n| stored.fetch(line.delete_prefix("added "), [0]).first < n }
  sent = lines.grep(/\Asent /).tally
  twice = stored.count { |id, (n, _)| n > sent.fetch("sent #{id}", 0) }
  gaps = stored.count { |_, (n, top)| n != top }
  stale = lines.grep(/\ASTALE/)

  puts "起こしたこと: #{chaos}"
  puts "結果: #{lines.map { |line| line.split.first(line.start_with?('error') ? 2 : 1).join(' ') }.tally}"
  puts "保存されたイベント: #{stored.values.sum(&:first)}"
  puts "消えたイベントのある集約: #{lost} / 2回処理された集約: #{twice} / 番号の抜けた集約: #{gaps} / 誤った拒否: #{stale.size}"
  puts Dir[File.join(dir, "*.err")].flat_map { |path| File.readlines(path) }.map { |l| l.gsub(/\h{8}-[\h-]+/, "ID")[0, 110] }.tally.sort_by { |_, n| -n }.first(8).map { |l, n| "#{n}x #{l}" } if ENV["VERBOSE"]
  ok = lost.zero? && twice.zero? && gaps.zero? && stale.empty? && added.any?
  ok &&= lines.none? { |line| line.start_with?("error", "not_owner") } if DEPLOY
  puts ok ? "OK" : "NG"
  exit(ok)
end
