namespace :projections do
  desc "読みモデルを全部消して、イベントストアの全イベントから作り直す"
  task rebuild: :environment do
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Projections.rebuild!
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    puts "#{StoredEvent.count}件のイベントから作り直しました " \
         "（出品 #{AuctionListing.count}件 / 入札 #{Bid.count}件、#{elapsed.round(2)}秒）"
  end
end

namespace :auction do
  desc "1つの出品に大勢が同時に入札する（AUCTION_ID=既存の出品 THREADS=20 BIDS=10）"
  task bidding_war: :environment do
    threads = Integer(ENV.fetch("THREADS", 20))
    per_thread = Integer(ENV.fetch("BIDS", 10))

    id = ENV["AUCTION_ID"] || SecureRandom.alphanumeric(8).downcase.tap do |new_id|
      Auction.ref(new_id).call(Auction::Open["競り合いデモ", "auctioneer", 1000, nil])
    end
    auction = Auction.ref(id)
    stream = StoredEvent.for_stream(auction.stream_id)
    before = stream.count
    starting_price = stream.where(event_type: Auction::Opened.name).first.event.starting_price

    puts "#{threads}人が #{per_thread}回ずつ、同じ出品（#{id}）に同時に入札します..."
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    results = threads.times.map do |t|
      Thread.new do
        bidder = "bidder-#{t + 1}"
        per_thread.times.map do |round|
          # 今の価格は見ずに、ラウンドが進むごとに上がる額で入札する。
          # 他の人の入札が先に処理されていれば、アクターが拒否して終わり（やり直さない）
          amount = starting_price + (round * threads + rand(threads * 2)) * Auction::MIN_INCREMENT
          auction.call(Auction::PlaceBid[bidder, amount])
          [amount, :ok]
        rescue Auction::Refused => e
          [amount, e.reason]
        end
      end
    end.flat_map(&:value)

    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    accepted = results.filter_map { |amount, result| amount if result == :ok }
    rejected = results.filter_map { |_, result| result unless result == :ok }.tally
    bids = stream.offset(before).map(&:event).grep(Auction::BidPlaced)
    increasing = bids.map(&:amount).each_cons(2).all? { |a, b| b >= a + Auction::MIN_INCREMENT }

    puts
    puts "入札 #{results.size}件（#{(results.size / elapsed).round}件/秒）"
    puts "  受理: #{accepted.size}件"
    rejected.each { |reason, count| puts "  拒否: #{count}件（#{ApplicationController.helpers.rejection_message(reason)}）" }
    puts
    puts "確認"
    puts "  受理した入札 = 記録された入札イベント: #{accepted.sort == bids.map(&:amount) ? 'OK' : 'NG'}"
    puts "  入札額は常に前の最高額 + #{Auction::MIN_INCREMENT}円以上: #{increasing ? 'OK' : 'NG'}"
    puts "  最後の入札 = 受理した最高額（#{accepted.max}円）: #{bids.last&.amount == accepted.max ? 'OK' : 'NG'}"
    puts
    puts "画面で見る: http://localhost:3000/auctions/#{id}"
  end

  desc "入札を続けて、サーバーを入れ替えても失敗しないかを見る（DURATION=60 秒）"
  task steady_bids: :environment do
    seconds = Integer(ENV.fetch("DURATION", 60))
    now = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
    show_owners = lambda do
      rows = ActiveRecord::Base.uncached do
        ActiveRecord::Base.connection.select_rows(
          "SELECT n.address, count(s.slot) FROM rabes_nodes n LEFT JOIN rabes_slots s ON s.node_id = n.id GROUP BY 1 ORDER BY 1"
        )
      end
      puts "担当: #{rows.map { |address, slots| "#{address}=#{slots}スロット" }.join(' / ')}"
    end

    # 出品ごとに1人ずつ、必ず受理される額で入札し続ける
    ids = Array.new(8) { SecureRandom.alphanumeric(8).downcase }
    ids.each { |id| Auction.ref(id).call(Auction::Open["入れ替えの試験", "auctioneer", 1000, nil]) }
    show_owners.call

    finish = now.() + seconds
    results = ids.map do |id|
      Thread.new do
        bids = 0
        longest = 0
        errors = []
        while now.() < finish
          started = now.()
          begin
            Auction.ref(id).call(Auction::PlaceBid["bidder-#{bids % 2}", 1000 + (bids * Auction::MIN_INCREMENT)])
            bids += 1
          rescue StandardError => e
            errors << e.class.name
            break # 処理されたか分からないので、この出品はここでやめる
          end
          longest = [longest, now.() - started].max
          sleep 0.02
        end
        [id, bids, longest, errors]
      end
    end
    until now.() >= finish
      sleep [10, [finish - now.(), 0.1].max].min
      show_owners.call
    end
    results = results.map(&:value)

    lost = results.count do |id, bids, _, _|
      StoredEvent.for_stream(Auction.ref(id).stream_id).map(&:event).grep(Auction::BidPlaced).size < bids
    end
    errors = results.flat_map(&:last)
    puts "入札 #{results.sum { |r| r[1] }}件、いちばん待った入札 #{results.map { |r| r[2] }.max.round(2)}秒"
    puts "失敗した入札: #{errors.empty? ? '0件 OK' : "#{errors.tally} NG"}"
    puts "イベントが消えた出品: #{lost.zero? ? '0件 OK' : "#{lost}件 NG"}"
    abort if errors.any? || lost.positive?
  end
end
