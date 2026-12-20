require "test_helper"

# 同じ出品への入札は、アクターのメールボックスに並んで1件ずつ処理される。
# ロックを書かなくても「読んで比べて書く」が競合しないことを、同時入札で確かめる
class ConcurrentBiddingTest < ActiveSupport::TestCase
  test "大勢が同時に入札しても、受理された入札は単調に増え、取りこぼしもない" do
    auction = new_auction(starting_price: 1000)
    bids = -> { StoredEvent.stream(auction.stream_id).map(&:event).grep(Auction::BidPlaced) }

    results = 10.times.map do |t|
      Thread.new do
        5.times.map do
          # 最新の価格をイベントストアから見て入札する。届くまでに他の入札が先に通っているかもしれない
          amount = (bids.call.last&.amount&.+(Auction::MIN_INCREMENT) || 1000) + rand(0..2) * Auction::MIN_INCREMENT
          bid(auction, "bidder-#{t}", amount)
          amount
        rescue Auction::Refused
          nil
        end
      end
    end.flat_map(&:value)

    accepted = results.compact
    amounts = bids.call.map(&:amount)

    assert_operator accepted.size, :>, 0
    assert_equal accepted.sort, amounts
    assert amounts.each_cons(2).all? { |a, b| b >= a + Auction::MIN_INCREMENT }
  end
end
