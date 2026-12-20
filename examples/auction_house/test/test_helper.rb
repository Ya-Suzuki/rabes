ENV["RAILS_ENV"] ||= "test"
require_relative "../config/environment"
require "rails/test_help"

module ActiveSupport
  class TestCase
    # Rabesのシャード（Ractor）とイベントの発行スレッドはプロセスに1つずつなので、並列実行しない
    parallelize(workers: 1)

    # イベントはRabesが自分のコネクションで書くので、テストのトランザクションでは
    # 巻き戻らない。読みモデルと合わせるため、テストごとに全部消す
    self.use_transactional_tests = false

    setup do
      ActiveRecord::Base.connection.execute(
        "TRUNCATE rabes_events, rabes_snapshots, auction_listings, bids, stream_checkpoints"
      )
    end

    # このテストで書いたイベントが読みモデルに反映され終わってから次へ進む
    # （反映が後から届くと、次のテストのデータに混ざる）
    teardown do
      Rabes.shutdown # メモリ上のアクターを捨てる。シャードは溜まっていた分を処理してから止まる
      Projections.wait_until_caught_up
    end

    # 出品済みの Auction への参照を返す
    def new_auction(title: "テスト品", seller: "seller", starting_price: 1000, buyout_price: nil)
      Auction.ref(SecureRandom.alphanumeric(8).downcase).tap do |auction|
        auction.call(Auction::Open[title, seller, starting_price, buyout_price])
      end
    end

    def bid(auction, bidder, amount) = auction.call(Auction::PlaceBid[bidder, amount])
    def close(auction, requested_by) = auction.call(Auction::Close[requested_by])
  end
end
