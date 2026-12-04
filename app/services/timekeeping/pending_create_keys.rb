# frozen_string_literal: true

require "securerandom"

module Timekeeping
  # Gives a create sent without an Idempotency-Key the key of an identical
  # create whose try has ended without success, so its re-send forwards the
  # same key and the stored receipt answers it.
  #
  # A create whose answer failed (a timeout, a 503) may still have committed
  # in the store that owns the entries. Its client re-sends it under a new
  # request id, so a key derived from the request id would differ and a second
  # entry would be written. The slot (WriteContext#pending_create_slot) names
  # the company, actor, agent, path and body of the create.
  #
  # A first try holds a session advisory lock on its new key while it runs.
  # Identical creates sent while it runs cannot take that key, so each gets
  # its own key and both are stored: neither has had a failed answer yet. Once
  # the first try ends without success, its lock is gone and every later
  # identical create takes its key, overlapping re-sends included. No write is
  # needed to mark a try as ended: the lock goes when the try unlocks it or
  # when its database session ends, so a crash or a failed database write
  # after the remote commit still leaves the key for the re-send.
  #
  # The key itself is random: a key built from the request values would be
  # predictable and could replay another action's answer. Only a success
  # deletes the row, so a later create with the same values is a new save
  # under a new key. A refusal keeps the row: another try under the same key
  # may still commit, and a refused try stores no receipt, so its re-send is
  # evaluated again under that key.
  #
  # Rows have no expiry: Timekeeping keeps a receipt until it is removed
  # (contracts/timekeeping/idempotency.yml retention_hours is a minimum), so a
  # timer could replace a key whose receipt still answers.
  module PendingCreateKeys
    # The lock name of a first try's key; the prefix keeps it apart from every
    # other advisory lock the app takes.
    LOCK_NAME_SQL = "hashtextextended('timekeeping_pending_create_key:' || key, 0)"

    # The oldest key of the slot whose first try is not running. A shared
    # transaction-level try lock fails only while the first try holds its
    # exclusive lock, and ends with the statement, so re-sends never block
    # each other or the first try.
    TAKE_SQL = <<~SQL.squish
      SELECT key FROM timekeeping_pending_create_keys
      WHERE slot_digest = ? AND pg_try_advisory_xact_lock_shared(#{LOCK_NAME_SQL})
      ORDER BY id LIMIT 1
    SQL
    # Locks the new key in the statement that inserts it, so no other
    # session sees the row before its first try holds the lock. The lock
    # call returns void, which the driver cannot read, so it is cast to text.
    INSERT_SQL = <<~SQL.squish
      INSERT INTO timekeeping_pending_create_keys (company_id, slot_digest, key, created_at)
      VALUES (?, ?, ?, ?)
      RETURNING key, pg_advisory_lock(#{LOCK_NAME_SQL})::text AS locked
    SQL
    UNLOCK_SQL = "SELECT pg_advisory_unlock(#{LOCK_NAME_SQL}) FROM (SELECT ?::text AS key) AS held".freeze
    RELEASE_SQL = "DELETE FROM timekeeping_pending_create_keys WHERE slot_digest = ? AND key = ?"

    module_function

    # Yields the key the create runs under and returns the block's value. A
    # block that returns is a success, so the key is deleted; a block that
    # raises leaves the key for the slot's next create. One connection serves
    # the whole block, because a session lock belongs to the connection that
    # took it.
    def with_key(company_id:, slot:, now: Time.current)
      ApplicationRecord.with_connection do |connection|
        taken = select_key(connection, TAKE_SQL, slot)
        key = taken || select_key(connection, INSERT_SQL, company_id, slot, SecureRandom.uuid, now)
        begin
          yield(key).tap { release(slot:, key:) }
        ensure
          # A re-send took no lock. An unlock that fails because the
          # connection broke is not needed: the lock ended with the session.
          select_key(connection, UNLOCK_SQL, key) unless taken
        end
      end
    end

    # Drops the key once the create it names succeeded. Only the named key is
    # dropped, so another save's key is never dropped.
    def release(slot:, key:)
      ApplicationRecord.with_connection do |connection|
        connection.exec_update(ApplicationRecord.sanitize_sql_array([RELEASE_SQL, slot, key]))
      end
    end

    # exec_query, not select_value: a select goes through the query cache, so
    # a second identical take in one cached block would get the first answer
    # back instead of running.
    def select_key(connection, sql, *values)
      connection.exec_query(ApplicationRecord.sanitize_sql_array([sql, *values])).rows.dig(0, 0)
    end
    private_class_method :select_key
  end
end
