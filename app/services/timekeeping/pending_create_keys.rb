# frozen_string_literal: true

require "securerandom"

module Timekeeping
  # Holds the Idempotency-Key of a create sent without one after that create
  # got a failed answer, so its re-send forwards the same key.
  #
  # A create whose answer failed (a timeout, a 503) may still have committed
  # in the store that owns the entries. Its client re-sends it under a new
  # request id, so a key derived from the request id would differ and a second
  # entry would be written. The slot (WriteContext#pending_create_slot) names
  # the company, actor, agent, path and body of the create. A try that did not
  # succeed leaves its key in the slot, and the next try of that slot takes it,
  # so the stored receipt answers the re-send.
  #
  # A key is in flight while one try uses it, and no other try is given it.
  # Two identical creates sent at the same time are two saves, not a save and
  # its re-send, because neither has had a failed answer yet; each gets its own
  # key and both are stored. The key itself is random: a key built from the
  # request values would be predictable and could replay another action's
  # answer. Only a successful answer deletes the row, so a later create with
  # the same values is a new save under a new key. A refusal keeps the row:
  # another try under the same key may still commit, and a refused try stores
  # no receipt, so its re-send is evaluated again under that key.
  #
  # Rows have no expiry: Timekeeping keeps a receipt until it is removed
  # (contracts/timekeeping/idempotency.yml retention_hours is a minimum), so a
  # timer could replace a key whose receipt still answers.
  module PendingCreateKeys
    # Takes one key a failed try of the slot left, in one statement, so two
    # tries never take the same key. SKIP LOCKED lets a concurrent take pass
    # over the row another take has locked instead of waiting for it.
    TAKE_SQL = <<~SQL.squish
      UPDATE timekeeping_pending_create_keys SET in_flight = TRUE
      WHERE id = (
        SELECT id FROM timekeeping_pending_create_keys
        WHERE slot_digest = ? AND NOT in_flight
        ORDER BY id LIMIT 1
        FOR UPDATE SKIP LOCKED
      ) AND NOT in_flight
      RETURNING key
    SQL
    INSERT_SQL = <<~SQL.squish
      INSERT INTO timekeeping_pending_create_keys (company_id, slot_digest, key, in_flight, created_at)
      VALUES (?, ?, ?, TRUE, ?)
      RETURNING key
    SQL
    KEEP_SQL = "UPDATE timekeeping_pending_create_keys SET in_flight = FALSE WHERE slot_digest = ? AND key = ?"
    RELEASE_SQL = "DELETE FROM timekeeping_pending_create_keys WHERE slot_digest = ? AND key = ?"

    module_function

    # Returns a key a failed try of the slot left, or a new random one. The
    # key is in flight until keep_for_resend or release is called with it.
    def claim(company_id:, slot:, now: Time.current)
      select_key(TAKE_SQL, slot) || select_key(INSERT_SQL, company_id, slot, SecureRandom.uuid, now)
    end

    # Leaves the key for the slot's next try after this try did not succeed.
    def keep_for_resend(slot:, key:)
      execute(KEEP_SQL, slot, key)
    end

    # Drops the key once the create it names succeeded. Only the named key is
    # dropped, so the key another try holds is never dropped.
    def release(slot:, key:)
      execute(RELEASE_SQL, slot, key)
    end

    # with_connection, not connection: the latter leases the connection to the
    # thread for good, so a worker thread would never return it to the pool.
    def execute(sql, *values)
      ApplicationRecord.with_connection do |connection|
        connection.exec_update(ApplicationRecord.sanitize_sql_array([sql, *values]))
      end
    end

    # exec_query, not select_value: a select goes through the query cache, so
    # a second identical take in one cached block would get the first answer
    # back instead of running.
    def select_key(sql, *values)
      ApplicationRecord.with_connection do |connection|
        connection.exec_query(ApplicationRecord.sanitize_sql_array([sql, *values])).rows.dig(0, 0)
      end
    end
    private_class_method :execute, :select_key
  end
end
