---
module: timekeeping
date: 2026-12-04
problem_type: design_pattern
component: service_layer
severity: high
audience: both
related_components:
  - database
tags:
  - advisory-lock
  - idempotency
  - pending-create-keys
  - concurrency
applies_when:
  - A table holds a retry key that must be shared by re-sends but not by concurrent first tries
  - Deciding when to delete a held retry key
---

# Mark a held key's running try with a session advisory lock, and release only on success

## Context

`Timekeeping::PendingCreateKeys` must give a re-send after a failed answer the key its failed try used. It must not give that key to an identical create sent while the first try still runs: neither has failed yet, so they are two saves and both must be stored. That needs a "first try still running" mark. Earlier versions of this change used an `in_flight` column. A crash, or a failed database write after Timekeeping had already committed, left the column set, so the next re-send skipped the key, inserted a new one and stored a second entry.

## Solution

- Hold the running mark as a session advisory lock on the key, not a column. `INSERT_SQL` takes `pg_advisory_lock(...)` in the same `INSERT ... RETURNING` that adds the key, so no other session sees the row before its lock exists. The lock call returns void, so it is cast to `::text`.
- Take a kept key with `pg_try_advisory_xact_lock_shared` in the `WHERE` of `TAKE_SQL`. The shared try lock fails only while a first try holds its exclusive lock, and ends with the statement, so overlapping re-sends all get the failed try's key and never block each other.
- Run the whole try on one connection (`ApplicationRecord.with_connection`), because a session lock belongs to the connection that took it. Unlock in `ensure`; if the connection broke, the lock already ended with the session.
- Delete the key only when the block returns (success). A refusal keeps it: another try under the same key may still commit, and a refused try stores no receipt, so its re-send is evaluated again.
- Give kept keys no expiry. The receipt they point at answers until removed, so a timer could replace a key whose receipt still answers.

## Why it matters

Anything the try must write to say "I am done" can fail after the irreversible remote commit. A session lock needs no write to end: unlock, process exit or a dropped connection all clear it. Releasing on refusal looks harmless, but one try can be refused (for example `StaleGeneration`) after another try committed under the same key and lost its answer; deleting the key then makes that re-send store a duplicate.

## Evidence

- PR #704 adds `app/services/timekeeping/pending_create_keys.rb` with `INSERT_SQL`, `TAKE_SQL`, `UNLOCK_SQL` and `with_key`, and `db/migrate/20261205000000_create_timekeeping_pending_create_keys.rb` with no running or expiry column.
- `spec/services/timekeeping/pending_create_keys_spec.rb` covers: separate keys for overlapping first tries, the failed key for every overlapping re-send, the key surviving a failed `release`, and the key becoming available after the holding session is disconnected.
- `spec/requests/api/v1/cli/timesheet_entries/idempotent_replay_spec.rb` example "keeps the held key of a keyless create the store refuses after the claim" expects one held key after a refusal.
