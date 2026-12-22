# frozen_string_literal: true

# Puma を実際に起動して、複数のプロセスで動くことを確かめる。通常のテストには含めない。
#
#   ruby test/cluster_check.rb
#
# 2ワーカーの Puma を2つ起動し、同じ出品に入札し続けながら片方を止める。
require "json"
require "net/http"
require "pg"

ROOT = File.expand_path("..", __dir__)
ENV_VARS = { "RAILS_ENV" => "test", "RABES_CLUSTER_SECRET" => "check", "RABES_CLUSTER_HOST" => "127.0.0.1",
             "RABES_SHARD_COUNT" => "2", "WEB_CONCURRENCY" => ENV.fetch("WORKERS", "2") }.freeze
PORT = Integer(ENV.fetch("PORT", 3901))
DB = PG.connect(host: ENV.fetch("DATABASE_HOST", "localhost"), dbname: ENV.fetch("DATABASE_NAME", "auction_house_test"), user: "rabes", password: "rabes")

def start_puma(port)
  spawn(ENV_VARS.merge("PORT" => port.to_s, "PIDFILE" => "/dev/null"), "bundle", "exec", "puma", "-C", "config/puma.rb",
        chdir: ROOT, out: ENV["VERBOSE"] ? :out : File::NULL, err: ENV["VERBOSE"] ? :err : File::NULL)
end

def eventually(what, timeout = 30)
  limit = Time.now + timeout
  until yield
    abort "NG: #{what}（#{timeout}秒以内に終わらない）" if Time.now > limit
    sleep 0.1
  end
end

def count(sql) = DB.exec(sql).getvalue(0, 0).to_i
def owned = DB.exec("SELECT COUNT(*) FROM rabes_slots WHERE node_id IS NOT NULL GROUP BY node_id").column_values(0).map(&:to_i).sort

def balanced?(nodes) = (counts = owned).size == nodes && counts.sum == 256 && counts.max <= (256.0 / nodes).ceil

# 画面と同じリクエストを送り、結果の知らせ（flash）を返す
class Browser
  AGENT = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36"

  def initialize(port) = @port = port

  def post(path, params = {})
    request = Net::HTTP::Post.new(path)
    request.set_form_data(params)
    response = send_request(request)
    [response["location"], send_request(Net::HTTP::Get.new(URI(response["location"]).path)).body.force_encoding("UTF-8")]
  end

  private

  def send_request(request)
    request["User-Agent"] = AGENT
    request["Cookie"] = @cookie if @cookie
    response = Net::HTTP.start("127.0.0.1", @port, read_timeout: 20) { |http| http.request(request) }
    @cookie = response["set-cookie"].split(";").first if response["set-cookie"]
    abort "NG: HTTP #{response.code} #{request.path}" if response.code.to_i >= 400
    response
  end
end

DB.exec("TRUNCATE rabes_events, rabes_snapshots, auction_listings, bids, stream_checkpoints")
DB.exec("DELETE FROM rabes_nodes; DELETE FROM rabes_slots")
workers = [ENV_VARS["WEB_CONCURRENCY"].to_i, 1].max
pumas = [start_puma(PORT), start_puma(PORT + 1)]
at_exit { pumas.each { |pid| Process.kill(:TERM, pid) rescue nil } } # rubocop:disable Style/RescueModifier

eventually("全プロセスの参加") { balanced?(workers * 2) }
puts "参加: #{owned.size}プロセス、担当 #{owned}"

location, = Browser.new(PORT).post("/auctions", "title" => "test", "starting_price" => "1000")
auction = location[%r{/auctions/\w+}]

stopping = false
bidders = Array.new(6) do |i|
  Thread.new do
    browser = Browser.new(PORT + 1)
    failures = Hash.new(0)
    sent = 0
    until stopping
      _, page = browser.post("#{auction}/bids", "amount" => (1000 + 100 * (sent * 6 + i)).to_s)
      sent += 1
      failures[page[/処理できませんでした（\w+）/]] += 1 if page.include?("処理できませんでした")
    end
    [sent, failures]
  end
end

sleep 1.5
Process.kill(:TERM, pumas.shift)
eventually("停止したサーバーの担当の引き継ぎ") { balanced?(workers) }
puts "片方を停止: #{owned.size}プロセス、担当 #{owned}"
sleep 1.5
stopping = true
results = bidders.map(&:value)

# 別のプロセス（rake と同じ立場）から送る
id = auction.split("/").last
output = IO.popen([ENV_VARS, "bin/rails", "runner", <<~RUBY, { chdir: ROOT, err: File::NULL }], &:read)
  puts Rabes.system.class
  puts Auction.ref("#{id}").call(Auction::PlaceBid["from-rake", 10_000_000])
RUBY

events = DB.exec_params("SELECT position, event_type, data FROM rabes_events WHERE stream_id = $1 ORDER BY position", ["Auction-#{id}"]).to_a
amounts = events.select { |e| e["event_type"] == "Auction::BidPlaced" }.map { |e| JSON.parse(e["data"])["amount"] }
eventually("読みモデルへの反映") { count("SELECT version FROM stream_checkpoints") == events.size }

checks = {
  "失敗した入札が無い" => results.all? { |_, failures| failures.empty? },
  "入札額が必ず上がっている" => amounts.each_cons(2).all? { |a, b| b >= a + 100 },
  "イベントの番号が続いている" => events.map { |e| e["position"].to_i } == (0...events.size).to_a,
  "rails runner は担当にならず送れる" => output.lines.map(&:chomp) == ["Rabes::Cluster::RemoteSystem", events.size.to_s]
}
puts "送った入札 #{results.sum(&:first)}件、受理 #{amounts.size}件"
Process.kill(:TERM, pumas.first)
Process.wait(pumas.shift)
checks["全部止めると参加者が居なくなる"] = count("SELECT COUNT(*) FROM rabes_nodes").zero?
checks.each { |name, ok| puts "#{ok ? 'OK' : 'NG'}: #{name}" }
puts results.map(&:last).reduce({}) { |a, b| a.merge(b) { |_, x, y| x + y } }
exit checks.values.all?
