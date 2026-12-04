---
module: invoices
date: 2026-12-02
problem_type: design_pattern
component: service_layer
severity: high
audience: both
related_components:
  - timekeeping
  - database
tags:
  - deadlock
  - advisory-lock
  - lock-ordering
  - retryable
  - multi-invoice-save
applies_when:
  - One transaction runs several reservation steps, one per invoice, and each takes per-entry locks held until commit
  - A step can answer "try again" instead of waiting, so the save can give up now and retry later
---

# Try claim locks without waiting in multi-request transactions

## Context

`Invoices::OtherInvoiceClaimCheck.lock_entries` sorts entry ids before locking, so one call never deadlocks with another single call. That guarantee does not cover a transaction that saves several invoices. The flush runs invoices one after another, and every claim lock taken along the way stays held until the whole save commits: the locks a sent invoice's `admit` takes, and the locks each draft's claim check takes.

So save A can lock entry 1 for its first invoice while save B locks entry 2. If A's next invoice needs entry 2 and B's next needs entry 1, each waits on the other. Sorting inside each request does not order locks across requests.

This happens whatever the service answered. Two saves can each admit a sent invoice (which sends no reservation to the service) and then prepare a draft over the entry the other one admitted. Both prepares are accepted, so a rule that waits on accepted answers still deadlocks.

## Solution

Never wait for a claim lock after the service answers. In `Timekeeping::ReservationClient#local_conflicts`, every answer calls `@claim_check.conflicts(request)`, which takes no `wait:` keyword, uses `pg_try_advisory_xact_lock` and returns `nil` when another transaction holds any of the locks. `ReservationClient#prepare` then decides:

- A company mismatch in an accepted answer (rule L8) is still refused with its `not_found` conflicts. That check needs no lock, so a busy lock does not turn it into a retry.
- A `prepared` answer whose claims could not be read becomes `retryable` with reason `ReservationClient::CLAIM_LOCK_BUSY_REASON` (`"claim_lock_busy"`). It must not be returned as `prepared`: that would settle a reservation nobody checked against other invoices' claims. The reason is the client's own, not one of the contract's error reasons.
- Any other answer (`retryable`, `committed`, `aborted`) is returned unchanged, because the coordinator never settles it.

When the locks are free, the check runs in full: a claimed entry gets an `on_another_invoice` refusal, also for a retryable answer, because no retry can clear another invoice's claim.

A `claim_lock_busy` outcome reaches `Invoices::OperationCoordinator` as `OperationErrors::PrepareRetryable`. The raise rolls back the save, which releases every claim lock it took, including any `try_lock_entries` took before it failed. The coordinator's after-rollback step then marks the intent `failed` and delivers the abort, so the service drops the provisional reservation.

The cost: a `prepared` answer that meets a lock held only briefly by an unrelated save now asks the caller to retry instead of waiting.

## Sent-invoice admit

`ReservationClient#admit` follows the same rule. It calls `@claim_check.conflicts(request)` and answers `retryable` with `claim_lock_busy` when that returns `nil`; otherwise it posts the service's `admit` route and checks the answer's entry companies and the local claims, as `prepare` does. (Before the contract had an admit route, `Invoices::LegacyReservations#admit` gave the verdict here.) `Invoices::ReservationBoundary.raise_unless_admitted!` raises `PrepareRetryable` with the reason for every admit answer that is neither `prepared` nor `refused`, so the save rolls back and never commits a sent invoice's new lines unchecked. That closes the crossing where each save prepares a draft first and then admits a sent invoice over the entry the other prepared, and the one where two saves admit two sent invoices in opposite order.

No app code calls the blocking `OtherInvoiceClaimCheck.lock_entries` any more.

## Why it matters

A deadlock here surfaces as `ActiveRecord::Deadlocked` and a 500, not a controlled result. A spec with one locking step per transaction cannot show it; it needs two transactions that each hold a lock the other then asks for. When you add locks to any path that runs once per invoice in a shared transaction, ask whether that path may return "try again". If it may, try the lock and back off instead of waiting. An answer that would otherwise be accepted unchecked must become that "try again", never a success.

## Evidence

- `app/services/invoices/other_invoice_claim_check.rb` holds `try_lock_entries`, which `conflicts` calls directly; `conflicts` has no waiting mode and rejects a `wait:` keyword with `ArgumentError`.
- `app/services/timekeeping/reservation_client.rb` holds `local_conflicts`, `prepare` and `CLAIM_LOCK_BUSY_REASON`.
- `spec/services/timekeeping/reservation_client_spec.rb` example "crossing sent-invoice admissions and accepted draft prepares end without a deadlock, persist no draft holding, and deliver each draft's abort exactly once" runs the crossing on two connections. Both saves raise `PrepareRetryable` with `claim_lock_busy`, and each draft's abort is delivered. With accepted answers forced to wait again, it failed with `ActiveRecord::Deadlocked`.
- The same file's example "a prepared answer over an entry another kept invoice claims is never accepted unchecked while another transaction holds its claim lock, and answers retryable claim_lock_busy without waiting" holds the lock on a second connection with `lock_timeout = '2s'`.
- The same file's example "crossing draft prepares followed by sent-invoice admissions over each other's entry end retryable without a deadlock, persist no draft holding, and deliver each draft's abort exactly once" runs the prepare-then-admit crossing.
- The same file's example "a retryable answer stays retryable without waiting when another transaction holds the entry's claim lock" covers a retryable answer.
- `spec/services/invoices/other_invoice_claim_check_spec.rb` example "without waiting, returns nil while another transaction holds a claim lock and the conflicts once it is free".
