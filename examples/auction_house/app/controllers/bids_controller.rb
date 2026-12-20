class BidsController < ApplicationController
  def create
    auction_id = params[:auction_id]
    version = Auction.ref(auction_id).call(Auction::PlaceBid[current_user, params[:amount].to_i])

    # call は保存後のバージョンを返す。その版のイベントを見れば、即決で終わったかが分かる
    case StoredEvent.event_at(Auction.stream_id(auction_id), version)
    in Auction::Closed(price:)
      redirect_to auction_path(auction_id), notice: "即決価格 #{helpers.yen(price)} で落札しました！"
    in Auction::BidPlaced(amount:)
      redirect_to auction_path(auction_id), notice: "#{helpers.yen(amount)} で入札しました"
    end
  rescue Auction::Refused => e
    redirect_to auction_path(auction_id), alert: helpers.rejection_message(e.reason)
  end
end
