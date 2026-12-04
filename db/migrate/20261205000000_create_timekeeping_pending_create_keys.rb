# frozen_string_literal: true

# The key a create sent without an Idempotency-Key forwards while it is
# pending. A create whose answer was lost may still have committed, and its
# client re-sends it under a new request id; the re-send finds the row for its
# slot and forwards the same key, so the stored receipt answers it instead of
# a second entry being written. Only a successful answer deletes the row, so a
# later save with the same values gets a new key and is stored; a refusal keeps
# it, because another try under the same key may still commit.
class CreateTimekeepingPendingCreateKeys < ActiveRecord::Migration[8.1]
  def change
    create_table :timekeeping_pending_create_keys do |t|
      t.bigint :company_id, null: false
      # Digest of the company, actor, agent, path and body of the create.
      t.string :slot_digest, null: false
      # A random key, never derived from the request values.
      t.string :key, null: false
      t.datetime :created_at, null: false
      # Receipts are kept 24 hours, so a held key past that could no longer
      # be replayed and is replaced by the next claim.
      t.datetime :expires_at, null: false

      t.index :slot_digest, unique: true
      t.index :expires_at
    end
  end
end
