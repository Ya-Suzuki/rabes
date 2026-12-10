# Rabesが書いたイベント（rabes_events）を読むためのモデル。書き込みはRabesだけが行う
class StoredEvent < ApplicationRecord
  self.table_name = "rabes_events"

  scope :ordered, -> { order(:stream_id, :position) }
  scope :for_stream, ->(stream_id) { where(stream_id:).order(:position) }

  def readonly? = true

  # 1始まりのversion（Rabesのversion = そのイベントまでのイベント数）
  def version = position + 1

  def event
    event_type.constantize.new(**data.symbolize_keys)
  end
end
