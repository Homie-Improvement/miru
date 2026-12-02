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
  - One transaction runs several reservation prepares, one per invoice, and each takes per-entry locks held until commit
  - A prepare answer is retryable, so the save can give up now and try again later
---

# Try claim locks without waiting on a retryable answer in multi-request transactions

## Context

`Invoices::OtherInvoiceClaimCheck.lock_entries` sorts entry ids before locking, so one call never deadlocks with another single call. That guarantee does not cover a transaction that saves several invoices. The flush prepares invoices one after another, and each check's transaction-scoped locks stay held until the whole save commits.

So save A can lock entry 1 for its first invoice while save B locks entry 2. If A's next invoice needs entry 2 and B's next needs entry 1, each waits on the other. Sorting inside each request does not order locks across requests.

## Solution

Wait for the locks only when you must. In `Timekeeping::ReservationClient#local_conflicts`:

- An accepted answer calls `@claim_check.conflicts(request, wait: true)`. The service now holds a provisional reservation that only this check can refuse, so it must get an answer.
- A retryable answer calls `conflicts(request, wait: false)`, which uses `pg_try_advisory_xact_lock`. If another transaction holds any of the locks, the check returns `nil` and the answer stays retryable, as it was before the check existed.

When the locks are free, the retryable answer still becomes an `on_another_invoice` refusal, because no retry can clear another invoice's claim.

## Why it matters

A deadlock here surfaces as `ActiveRecord::Deadlocked` and a 500, not the 422 the user should see. A spec with one prepare per transaction cannot show it. When you add locks to any path that runs once per invoice in a shared transaction, ask whether that path may simply return "try again". If it may, try the lock and back off instead of waiting.

## Evidence

- PR #633 adds `try_lock_entries` and the `wait:` keyword to `app/services/invoices/other_invoice_claim_check.rb`.
- PR #633 adds `local_conflicts` to `app/services/timekeeping/reservation_client.rb`; its comment explains that two multi-invoice saves over the same entries in opposite order would each wait for the other's lock.
- `spec/services/timekeeping/reservation_client_spec.rb` example "a retryable answer stays retryable without waiting when another transaction holds the entry's claim lock" holds the lock on a second connection with `lock_timeout = '2s'` and expects `retryable` with no conflicts. Per the review answer, the same example failed with `PG::LockNotAvailable` when the code was forced to wait.
- `spec/services/invoices/other_invoice_claim_check_spec.rb` example "without waiting, returns nil while another transaction holds a claim lock and the conflicts once it is free".
