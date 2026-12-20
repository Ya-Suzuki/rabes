# Rabesが書いたイベント（rabes_events）を読むためのモデル。書き込みはRabesだけが行う
class StoredEvent < ApplicationRecord
  self.table_name = "rabes_events"

  scope :ordered, -> { order(:stream_id, :position) }
  scope :for_stream, ->(stream_id) { where(stream_id:).order(:position) }

  # イベントは Rabes が自分のコネクションで書くので、Active Record のクエリキャッシュは
  # 書き込みに気づかない。書いた直後に読む画面では、キャッシュを通さずに読む

  # ストリームの全イベント（古い順）
  def self.stream(stream_id) = uncached { for_stream(stream_id).to_a }

  # ストリームの version 番目のイベント（version は1始まり）
  def self.event_at(stream_id, version) = uncached { find_by!(stream_id:, position: version - 1).event }

  def readonly? = true

  # 1始まりのversion（Rabesのversion = そのイベントまでのイベント数）
  def version = position + 1

  def event
    event_type.constantize.new(**data.symbolize_keys)
  end
end
