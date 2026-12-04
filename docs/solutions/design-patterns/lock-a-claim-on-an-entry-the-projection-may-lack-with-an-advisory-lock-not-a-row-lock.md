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
  - advisory-lock
  - projection
  - concurrency
  - invoice-claims
  - timekeeping-owner
applies_when:
  - Two saves must not both claim the same timesheet entry under the Timekeeping owner
  - The entry id can arrive before the timesheet_entries projection row exists
---

# Lock a claim on an entry the projection may lack with an advisory lock, not a row lock

## Context

Under the Timekeeping owner, a draft invoice prepare and a sent invoice's admit can claim the same entry at the same time. Each one reads the other invoice's claims, then writes its own. Without a lock that both take, each can read before the other commits, and both invoices then bill one entry.

The natural lock is a row lock on the `TimesheetEntry` row. But in the timekeeping state the monolith's `timesheet_entries` table is only a projection, and an entry the service knows about may not have arrived there yet. `SELECT ... FOR UPDATE` on a missing row locks nothing. A save that runs before the row lands takes no lock and sees no claim.

## Solution

Take a transaction-scoped Postgres advisory lock keyed on the company and the entry id. An advisory lock exists for any key, whether or not a row exists.

`Invoices::OtherInvoiceClaimCheck.try_lock_entries` runs `SELECT pg_try_advisory_xact_lock(hashtextextended(?, 0))` with the key `"invoice_entry_claim:#{company_id}:#{entry_id}"`, once per entry, in ascending id order. Both sides take the same lock before they read claims, through `OtherInvoiceClaimCheck#conflicts`:

- the draft's claim check, after the service answers its prepare;
- `Timekeeping::ReservationClient#admit`, before it posts the service's `admit` route (it called `Invoices::LegacyReservations.new.admit` here before that route existed).

The lock lasts until the outer invoice transaction ends. So whichever save locks first commits its line or holding before the other one reads claims. When the second save is an admit and the first save's transaction is still open, admit does not wait: it answers retryable `claim_lock_busy`, and `Invoices::ReservationBoundary.raise_unless_admitted!` rolls that save back. Once the first save has committed, an admit sees the claim and refuses with `on_another_invoice`.

A draft's claim check never waits either. After any service answer the adapter calls `conflicts(request)`, which only ever uses `pg_try_advisory_xact_lock`. If another transaction holds one of the locks, the check returns nil: a `prepared` answer becomes retryable `claim_lock_busy`, and any other answer is returned as it is. A later retry then reads the committed claim and refuses. This keeps two multi-invoice saves that lock entries in opposite order from waiting on each other; see `try-claim-locks-without-waiting-on-a-retryable-answer-in-multi-request-transactions.md` for the full rule.

## Why it matters

A row lock looks correct in every spec where the entry row already exists, so the gap stays hidden until production sends an entry ahead of its projection row. The result is silent double billing, not an error. Any new code that serializes on a projected row in the timekeeping state has the same gap and needs a key-based lock instead.

## Evidence

- PR #633 adds `app/services/invoices/other_invoice_claim_check.rb`. Its class comment says the lock is advisory because the entry may not be in the `timesheet_entries` projection yet, and a row lock cannot lock a row that does not exist. It also defines `try_lock_entries` and a `wait:` keyword on `conflicts`.
- PR #633 changes `app/services/timekeeping/reservation_client.rb` so `admit` calls `Invoices::OtherInvoiceClaimCheck.lock_entries` inside a transaction before `LegacyReservations#admit`, and `local_conflicts` passes `wait: false`.
- A later change removes the `wait:` keyword. `conflicts(request)` now calls `try_lock_entries` directly and returns nil when a lock is held elsewhere, and `local_conflicts` calls `@claim_check.conflicts(request)` for every answer.
- `spec/services/invoices/other_invoice_claim_check_spec.rb` example "takes the claim lock for an entry id that has no timesheet entry row" shows a second connection cannot take the lock for an id with no row.
- `spec/services/timekeeping/reservation_client_spec.rb` example "admit answers retryable claim_lock_busy without waiting while a draft's claim check holds the claim lock, and refuses on_another_invoice once the draft commits its claim" shows admit answering retryable while the draft's transaction is open, and refusing once the draft has committed.
- `spec/services/timekeeping/reservation_client_spec.rb` example "a retryable answer stays retryable without waiting when another transaction holds the entry's claim lock" shows the non-waiting case.
