# frozen_string_literal: true

# The key a create sent without an Idempotency-Key forwards. A create whose
# answer failed may still have committed, and its client re-sends it under a
# new request id; the re-send takes the key its failed try left in the slot,
# so the stored receipt answers it instead of a second entry being written.
# Only a successful answer deletes the row, so a later save with the same
# values gets a new key and is stored; a refusal keeps it, because another try
# under the same key may still commit.
class CreateTimekeepingPendingCreateKeys < ActiveRecord::Migration[8.1]
  def change
    create_table :timekeeping_pending_create_keys do |t|
      t.bigint :company_id, null: false
      # Digest of the company, actor, agent, path and body of the create.
      # Several rows can share a slot: identical creates sent at the same time
      # are separate saves, each with its own key.
      t.string :slot_digest, null: false
      # A random key, never derived from the request values.
      t.string :key, null: false
      # True while a try uses the key; a try that did not succeed sets it back
      # to false, so the slot's next try takes the key.
      t.boolean :in_flight, null: false, default: true
      t.datetime :created_at, null: false

      t.index [:slot_digest, :key], unique: true
    end
  end
end
