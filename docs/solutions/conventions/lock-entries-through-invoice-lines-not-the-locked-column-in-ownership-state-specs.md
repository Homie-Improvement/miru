---
module: spec/characterization
date: 2026-12-02
problem_type: convention
component: testing_framework
severity: medium
audience: both
related_components:
  - invoices
  - timekeeping
tags:
  - entry-locks
  - rollback-state
  - reservations
  - owned-entry
applies_when:
  - A spec needs a locked time entry and runs in more than one ownership state
  - A spec needs a sent invoice whose entries are locked
---

# Lock entries through invoice lines, not the locked column

## Context

The old invoice specs locked entries with `update_columns(locked: true)` or `update_all(locked: ...)` on `timesheet_entries`. Then they read the lock back with `entry.reload.locked`. That works only in the legacy state. In the rollback state, the `timesheet_entries` row is just a copy of the entry. The owner read, `owned_entry`, builds `locked` from the `reservations` table. In the timekeeping state, the live app owns the lock. So writing the column does not lock the entry, and reading it does not show the real lock.

## Solution

- Make locks the way production makes them. Creating an invoice line on an entry while the invoice is a draft locks that entry.
- For a sent invoice with locked entries, add the lines while the invoice is still a draft. Then set the status without callbacks, so no send runs:

```ruby
def locking_spec_sent_invoice
  invoice = create(:invoice, company:, client:)
  yield invoice
  invoice.update_column(:status, "sent")
  invoice
end
```

- Read every lock with `owned_entry(id)["locked"]` before and after the action under test. Do not use `reload.locked`.

## Why it matters

A lock written straight onto the column looks right in the legacy state. In rollback it leaves the entry unlocked. An example that proves an unlock could then pass without the code under test doing anything. An example that proves a lock is kept would fail for a reason unrelated to its subject. A lock made by line creation is a real reservation for this invoice in every state.

## Evidence

PR #631 adds the example "owned_entry in the rollback state ignores a lock written straight onto the projection row, so a store-direct save cannot fake a lock" to `spec/integration/timekeeping/owned_entries_spec.rb`. It writes `update_columns(locked: true)` onto the `timesheet_entries` row and asserts that `owned_entry(entry_id, state: "rollback").fetch("locked")` is `false`. The same PR replaces `force_locked` in `spec/characterization/invoice_entry_locking_spec.rb` with `locking_spec_sent_invoice` and lock checks through `expect_entries_state`, which reads `owned_entry`. The new meta spec `spec/meta/timekeeping_invoice_report_regression_specs_spec.rb` refuses `update_columns(locked:`, `update_all(locked:` and `.reload.locked` in the listed specs.
