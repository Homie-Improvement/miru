# frozen_string_literal: true

# The key a create sent without an Idempotency-Key forwards. A create whose
# answer failed may still have committed, and its client re-sends it under a
# new request id; the re-send takes the key its failed try left in the slot,
# so the stored receipt answers it instead of a second entry being written.
# Only a successful answer deletes the row, so a later save with the same
# values gets a new key and is stored; a refusal keeps it, because another try
# under the same key may still commit. Whether a key's first try is still
# running is held by a session advisory lock, not by a column
# (Timekeeping::PendingCreateKeys), so a lost database session never leaves a
# key marked as running.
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
      t.datetime :created_at, null: false

      t.index [:slot_digest, :key], unique: true
    end
  end
end
