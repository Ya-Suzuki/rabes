# サンプルの出品と入札を入れる。実行するたびに新しい出品が増える（イベントは消さない）

def open_auction(title, seller, starting_price, buyout_price = nil)
  Auction.ref(SecureRandom.alphanumeric(8).downcase).tap do |auction|
    auction.call(Auction::Open[title, seller, starting_price, buyout_price])
  end
end

def bid(auction, bidder, amount) = auction.call(Auction::PlaceBid[bidder, amount])
def close(auction, requested_by) = auction.call(Auction::Close[requested_by])

# クラスタを設定していても、サーバーを起動せずに入れられるよう、終わるまで自分が担当になる
Rabes.join_cluster do
  plate = open_auction("古伊万里の大皿", "yamada", 5000)
  bid(plate, "sato", 5000)
  bid(plate, "suzuki", 5500)
  bid(plate, "sato", 6000)
  bid(plate, "tanaka", 8000)
  bid(plate, "suzuki", 8500)

  camera = open_auction("ビンテージのフィルムカメラ", "kato", 12_000, 30_000)
  bid(camera, "tanaka", 12_000)
  bid(camera, "sato", 15_000)
  bid(camera, "tanaka", 40_000) # 即決価格以上 → 即決で落札

  tenugui = open_auction("手ぬぐい 5枚セット", "suzuki", 800)
  bid(tenugui, "yamada", 800)
  bid(tenugui, "kato", 1200)
  close(tenugui, "suzuki")

  toy = open_auction("昭和のブリキ玩具", "sato", 3000)
  close(toy, "sato") # 入札なし → 不成立

  rack = open_auction("木製のレコードラック", "tanaka", 4000)
  bid(rack, "kato", 4000)

  Projections.wait_until_caught_up
  puts "出品 #{AuctionListing.count}件 / 入札 #{Bid.count}件 / イベント #{StoredEvent.count}件"
end
