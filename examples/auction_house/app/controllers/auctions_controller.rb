class AuctionsController < ApplicationController
  # 一覧とランキングは読みモデルから（書き込みとは別のテーブル）
  def index
    @listings = AuctionListing.order(opened_at: :desc)
    @leaderboard = Leaderboard.top
  end

  def create
    id = SecureRandom.alphanumeric(8).downcase

    Auction.ref(id).call(Auction::Open[params[:title].to_s, current_user, params[:starting_price].to_i,
                                       params[:buyout_price].presence&.to_i])
    redirect_to auction_path(id), notice: "出品しました"
  rescue Auction::Refused => e
    redirect_to root_path, alert: helpers.rejection_message(e.reason)
  end

  # 詳細はイベントそのものを見せる。?at=N なら N件目のイベント時点の状態を再生して表示
  def show
    @auction_id = params[:id]
    @events = StoredEvent.stream(Auction.stream_id(@auction_id))
    raise ActiveRecord::RecordNotFound if @events.empty?

    # 状態はどこにも保存していない。イベントストアのイベントを再生して作る
    @states = Auction.history(@events.map(&:event))
    @at = params[:at]&.to_i&.clamp(1, @events.size)
    @state = @states[@at || @events.size]
    @listing_version = StreamCheckpoint.find_by(stream_id: Auction.stream_id(@auction_id))&.version || 0
  end

  def close
    Auction.ref(params[:id]).call(Auction::Close[current_user])
    redirect_to auction_path(params[:id]), notice: "出品を終了しました"
  rescue Auction::Refused => e
    redirect_to auction_path(params[:id]), alert: helpers.rejection_message(e.reason)
  end
end
