require "test_helper"

# 集約のテストは「過去のイベント（given）+ コマンド（when）→ 新しいイベント（then）」で書ける。
# 集約は apply したイベントを溜めるだけで保存しないので、DBもアクターも要らない
class AuctionTest < ActiveSupport::TestCase
  OPENED = Auction::Opened["古伊万里の大皿", "alice", 1000, nil]

  # given のイベントを再生した集約にコマンドを渡し、apply されたイベントを返す
  def decide(given, command)
    auction = Auction.replay(given)
    auction.handle(command)
    auction.pending_events
  end

  def assert_refused(reason, given, command)
    error = assert_raises(Auction::Refused) { decide(given, command) }
    assert_equal reason, error.reason
  end

  test "開始価格から入札できる" do
    assert_equal [Auction::BidPlaced["bob", 1000]], decide([OPENED], Auction::PlaceBid["bob", 1000])
  end

  test "2件目以降は最高額 + 最小単位以上" do
    given = [OPENED, Auction::BidPlaced["bob", 1000]]

    assert_refused :bid_too_low, given, Auction::PlaceBid["carol", 1099]
    assert_equal [Auction::BidPlaced["carol", 1100]], decide(given, Auction::PlaceBid["carol", 1100])
  end

  test "出品者と最高額の入札者は入札できない" do
    given = [OPENED, Auction::BidPlaced["bob", 1000]]

    assert_refused :seller_cannot_bid, given, Auction::PlaceBid["alice", 5000]
    assert_refused :already_leading, given, Auction::PlaceBid["bob", 5000]
  end

  test "即決価格以上の入札は、入札と終了の2つのイベントになる" do
    given = [Auction::Opened["カメラ", "alice", 1000, 3000]]

    assert_equal [Auction::BidPlaced["bob", 3000], Auction::Closed["bob", 3000, "buyout"]],
                 decide(given, Auction::PlaceBid["bob", 9999])
  end

  test "終了は出品者だけができ、入札がなければ不成立" do
    assert_refused :not_seller, [OPENED], Auction::Close["bob"]
    assert_equal [Auction::Closed[nil, nil, "seller"]], decide([OPENED], Auction::Close["alice"])
  end

  test "終了後は入札も終了もできない" do
    given = [OPENED, Auction::Closed[nil, nil, "seller"]]

    assert_refused :closed, given, Auction::PlaceBid["bob", 5000]
    assert_refused :closed, given, Auction::Close["alice"]
  end

  test "出品前は何もできず、出品は1回だけ" do
    assert_refused :not_open, [], Auction::PlaceBid["bob", 1000]
    assert_refused :already_opened, [OPENED], Auction::Open["別の皿", "alice", 1, nil]
  end

  test "出品の入力チェック" do
    assert_refused :title_blank, [], Auction::Open[" ", "alice", 1000, nil]
    assert_refused :invalid_price, [], Auction::Open["皿", "alice", 0, nil]
    assert_refused :invalid_buyout_price, [], Auction::Open["皿", "alice", 1000, 1000]
  end

  test "history はイベントごとの状態を再生する" do
    states = Auction.history([OPENED, Auction::BidPlaced["bob", 1000], Auction::BidPlaced["carol", 1500]])

    assert_equal [:draft, :open, :open, :open], states.map(&:status)
    assert_equal [nil, nil, 1000, 1500], states.map(&:price)
    assert_equal %w[bob carol], states.last.bidders
    assert states.all? { _1.pending_events.empty? } # 再生は記録しない
  end
end
