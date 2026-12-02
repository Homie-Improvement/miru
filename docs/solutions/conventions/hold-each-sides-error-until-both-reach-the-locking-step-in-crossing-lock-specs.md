---
module: invoices
date: 2026-12-02
problem_type: convention
component: testing_framework
severity: medium
audience: both
related_components:
  - timekeeping
  - service_layer
tags:
  - deadlock
  - advisory-lock
  - committed-data
  - concurrency-spec
  - claim-lock
applies_when:
  - A spec runs two transactions on two connections that each hold one lock and then ask for the lock the other holds
  - The code under test must give up without waiting, and the spec must show both sides give up
---

# Hold each side's error until both reach the locking step in crossing-lock specs

## Context

A crossing-lock spec runs two saves at once. Save 0 locks entry 0 and then asks for entry 1. Save 1 locks entry 1 and then asks for entry 0. Before the fix, both saves wait and Postgres raises `ActiveRecord::Deadlocked`. After the fix, both saves should try the lock, find it busy, and end with a retryable error.

The trap is the rollback. If save 0 raises and rolls back at once, it releases entry 0. Save 1 may then take entry 0 and succeed. The spec now sees one retryable error and one success, or two errors, depending on thread timing. It cannot prove that both sides give up without waiting.

## Solution

Keep both transactions open until both have run the step under test. In each thread:

1. Open the transaction and take the first lock (here, `client.admit` for the sent invoice).
2. Signal on a queue, then wait on a per-thread `go` queue until both threads have their first lock.
3. Run the step under test inside `begin ... rescue`, and store the error. Do not let it leave the transaction yet.
4. Signal on a `prepared` queue, then wait on a per-thread `finish` queue.
5. Re-raise the stored error. The transaction rolls back now.

The main thread releases `go` only after both admits, and `finish` only after both prepares. Use `pop(timeout:)` on every queue, so a hang fails the example. Stop the threads in `ensure`.

Then assert the exact error class and reason for both threads, not only that neither deadlocked. In PR #635 that is `[Invoices::OperationErrors::PrepareRetryable] * 2` with messages `%w[claim_lock_busy claim_lock_busy]`.

## Why it matters

Without the hold, the spec is flaky on fixed code and does not test what it claims. A side that fails fast can let the other side through, so a passing run may not show that the second side also refused to wait. With the hold, the outcome is fixed: both sides must meet a busy lock. On the old code, both sides block on each other and Postgres raises `ActiveRecord::Deadlocked`.

## Evidence

- PR #635 adds the example "crossing sent-invoice admissions and accepted draft prepares end without a deadlock, persist no draft holding, and deliver each draft's abort exactly once" to `spec/services/timekeeping/reservation_client_spec.rb`. Its `save` lambda rescues `Invoices::OperationErrors::Retryable` and `Refused` into `error`, pushes to `prepared`, waits on `finish[index]`, and only then runs `raise error if error`. Its comment says neither save rolls back until both have prepared, so neither can free a lock before the other one tries it.
- The same example releases `go` after `2.times { admitted.pop(timeout: 10) }` and `finish` after `2.times { prepared.pop(timeout: 15) }`, and calls `stop_committed_data_threads` in `ensure`.
- It asserts `results.map(&:class)` equals `[Invoices::OperationErrors::PrepareRetryable] * 2` and `results.map(&:message)` equals `%w[claim_lock_busy claim_lock_busy]`.
