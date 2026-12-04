# frozen_string_literal: true

require "securerandom"

module Timekeeping
  # Holds the Idempotency-Key of a create sent without one while that create
  # is pending, so a re-send of the same create forwards the same key.
  #
  # A create whose answer was lost (a timeout, a 503) may still have committed
  # in the store that owns the entries. Its client re-sends it under a new
  # request id, so a key derived from the request id would differ and a second
  # entry would be written. The slot (WriteContext#pending_create_slot) names
  # the company, actor, agent, path and body of the create, so every re-send
  # claims the same row and forwards its key, and the stored receipt answers.
  #
  # The key itself is random: a key built from the request values would be
  # predictable and could replay another action's answer. A successful answer
  # releases the row, and so does a refusal of the try that claimed it, so a
  # later create with the same values is a new save under a new key, not a
  # replay of the first one.
  module PendingCreateKeys
    # The receipts a held key can still be replayed from are kept this long
    # (contracts/timekeeping/idempotency.yml retention_hours), so an older
    # held key is replaced by the next claim.
    RETENTION = 24.hours

    # A release can delete the row between the insert that found it and the
    # read of its key; the claim then simply runs again.
    CLAIM_ATTEMPTS = 3

    # Inserts a new key for the slot, or keeps the unexpired key already held
    # there. Concurrent claims of one slot wait on each other through the
    # unique index, so they all return one key.
    CLAIM_SQL = <<~SQL.squish
      INSERT INTO timekeeping_pending_create_keys (company_id, slot_digest, key, created_at, expires_at)
      VALUES (?, ?, ?, ?, ?)
      ON CONFLICT (slot_digest) DO UPDATE
        SET company_id = EXCLUDED.company_id, key = EXCLUDED.key,
            created_at = EXCLUDED.created_at, expires_at = EXCLUDED.expires_at
        WHERE timekeeping_pending_create_keys.expires_at <= EXCLUDED.created_at
      RETURNING key
    SQL
    HELD_SQL = "SELECT key FROM timekeeping_pending_create_keys WHERE slot_digest = ?"
    RELEASE_SQL = "DELETE FROM timekeeping_pending_create_keys WHERE slot_digest = ? AND key = ?"
    PRUNE_SQL = "DELETE FROM timekeeping_pending_create_keys WHERE expires_at <= ?"

    module_function

    # Returns the key the slot holds, claiming candidate when it holds none or
    # only an expired one. A caller that passes its own candidate can tell from
    # the answer whether an earlier try already held the slot.
    def claim(company_id:, slot:, now: Time.current, candidate: SecureRandom.uuid)
      CLAIM_ATTEMPTS.times do
        key = held_or_inserted_key(company_id:, slot:, now:, candidate:)
        return key if key
      end
      # Rendered as the retryable 503, which is what the client should do.
      raise EntryWriteClient::Error, "the pending create key was released while it was being claimed"
    end

    # Drops the slot's key once the create it names has a final answer. Only
    # the named key is dropped, so a late answer of an older attempt never
    # drops the key a pending re-send holds now.
    def release(slot:, key:)
      execute(RELEASE_SQL, slot, key)
    end

    def held_or_inserted_key(company_id:, slot:, now:, candidate:)
      execute(PRUNE_SQL, now)
      select_key(CLAIM_SQL, company_id, slot, candidate, now, now + RETENTION) || select_key(HELD_SQL, slot)
    end

    # with_connection, not connection: the latter leases the connection to the
    # thread for good, so a worker thread would never return it to the pool.
    def execute(sql, *values)
      ApplicationRecord.with_connection do |connection|
        connection.exec_delete(ApplicationRecord.sanitize_sql_array([sql, *values]))
      end
    end

    def select_key(sql, *values)
      ApplicationRecord.with_connection do |connection|
        connection.select_value(ApplicationRecord.sanitize_sql_array([sql, *values]))
      end
    end
    private_class_method :held_or_inserted_key, :execute, :select_key
  end
end
