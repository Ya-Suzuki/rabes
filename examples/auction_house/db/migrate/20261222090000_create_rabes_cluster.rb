# frozen_string_literal: true

# Which process owns which aggregates (config.rabes[:cluster])
class CreateRabesCluster < ActiveRecord::Migration[8.1]
  def change
    create_table :rabes_nodes, id: false do |t|
      t.uuid :id, null: false, primary_key: true
      t.string :address, null: false
      t.timestamptz :expires_at, null: false
      t.boolean :leaving, null: false, default: false
    end

    create_table :rabes_slots, id: false do |t|
      t.integer :slot, null: false, primary_key: true
      t.uuid :node_id
    end

    create_table :rabes_fences, id: false do |t|
      t.uuid :node_id, null: false, primary_key: true
      t.timestamptz :created_at, default: -> { "NOW()" }
    end
  end
end
