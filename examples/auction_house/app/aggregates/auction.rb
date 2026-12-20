# frozen_string_literal: true

# 1つの出品 = 1つの集約（アクター）。
#
# 同じ出品への入札は、このアクターのメールボックスに並んで1件ずつ処理される。
# 「最高額を読んで、それより高ければ書く」がロックなしで正しく動くのはこのため。
#
# コマンドとイベントのハンドラはシャードRactorの中で実行されるので、ActiveRecordや
# グローバルな状態には触れない（触れるのはコマンド・イベントと、集約自身の状態だけ）。
#
#   Auction.ref(id).call(Auction::PlaceBid["bob", 1200])  # => 保存後のバージョン
class Auction < Rabes::Aggregate
  MIN_INCREMENT = 100

  # --- Commands ---
  Open = Data.define(:title, :seller, :starting_price, :buyout_price)
  PlaceBid = Data.define(:bidder, :amount)
  Close = Data.define(:requested_by)

  # --- Events（過去形。一度書いたら変えない） ---
  Opened = Data.define(:title, :seller, :starting_price, :buyout_price)
  BidPlaced = Data.define(:bidder, :amount)
  # winner が nil なら入札なしで終了（不成立）。reason は "buyout" か "seller"
  Closed = Data.define(:winner, :price, :reason)

  # 断った理由。reason（Symbol）で画面の文言を引く
  class Refused < Rabes::Rejected
    attr_reader :reason

    def initialize(reason)
      @reason = reason
      super(reason.to_s)
    end
  end

  # 状態。画面（ある時点を再生した集約）から読めるようにしている
  attr_reader :status, :title, :seller, :starting_price, :buyout_price,
              :price, :leader, :bid_count, :bidders, :winner, :final_price, :close_reason

  # イベント列の各時点を再生した集約を返す（タイムトラベル表示用）。0番目は出品前
  def self.history(events)
    (0..events.size).map { |n| replay(events.first(n)) }
  end

  def initialize
    @status = :draft
    @bid_count = 0
    @bidders = []
  end

  # 次に入札できる最低額
  def minimum_bid
    @price ? @price + MIN_INCREMENT : @starting_price
  end

  # --- コマンド → イベント（判断） ---

  command Open do |cmd|
    refuse :already_opened unless @status == :draft
    refuse :title_blank if cmd.title.strip.empty?
    refuse :invalid_price unless cmd.starting_price.positive?
    refuse :invalid_buyout_price if cmd.buyout_price && cmd.buyout_price <= cmd.starting_price

    apply Opened[cmd.title, cmd.seller, cmd.starting_price, cmd.buyout_price]
  end

  command PlaceBid do |cmd|
    refuse_unless_open
    refuse :seller_cannot_bid if cmd.bidder == @seller
    refuse :already_leading if cmd.bidder == @leader
    refuse :bid_too_low if cmd.amount < minimum_bid

    if @buyout_price && cmd.amount >= @buyout_price
      # 即決: 1つのコマンドから2つのイベント。同じトランザクションで書かれる
      apply BidPlaced[cmd.bidder, @buyout_price], Closed[cmd.bidder, @buyout_price, "buyout"]
    else
      apply BidPlaced[cmd.bidder, cmd.amount]
    end
  end

  command Close do |cmd|
    refuse_unless_open
    refuse :not_seller if cmd.requested_by != @seller

    apply Closed[@leader, @price, "seller"]
  end

  # --- イベント → 状態（状態が変わるのはここだけ） ---

  on Opened do |event|
    @status = :open
    @title = event.title
    @seller = event.seller
    @starting_price = event.starting_price
    @buyout_price = event.buyout_price
  end

  on BidPlaced do |event|
    @price = event.amount
    @leader = event.bidder
    @bid_count += 1
    @bidders |= [event.bidder]
  end

  on Closed do |event|
    @status = :closed
    @winner = event.winner
    @final_price = event.price
    @close_reason = event.reason
  end

  private

  def refuse(reason)
    raise Refused, reason
  end

  def refuse_unless_open
    refuse(@status == :closed ? :closed : :not_open) unless @status == :open
  end
end
