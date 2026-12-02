---
module: invoices
date: 2026-12-02
problem_type: design_pattern
component: api_layer
severity: high
audience: both
related_components:
  - timekeeping
  - service_layer
tags:
  - rescue-from
  - transactions
  - after-rollback
  - abort-cleanup
  - error-handler
applies_when:
  - Turning an error raised during an invoice save into a controlled HTTP answer
  - Tempted to rescue an Invoices::OperationErrors error inside Timekeeping::BillingFence.transaction or a service
---

# Map invoice save errors with a controller rescue_from so rollback and abort cleanup run first

## Context

In `Api::V1::InvoicesController#create` and `#update`, the save runs inside `Timekeeping::BillingFence.transaction`. A save that reserves time entries records an operation intent. When the transaction rolls back, the coordinator's `after_rollback` hook marks that intent `failed` and writes an `abort` outbox row. Delivering that row releases the reservation on the timekeeping side.

When such a save raises, for example `Invoices::OperationErrors::PrepareRetryable` with reason `claim_lock_busy`, the user should get a controlled answer instead of a 500.

## Solution

Map the error in `ErrorHandler` with `rescue_from`. Do not rescue it inside the transaction, the coordinator or any service. Rails runs a controller `rescue_from` handler only after the exception has left the outermost transaction. By then the save has rolled back, and the `after_rollback` hook has failed the intent and written the abort row.

```ruby
rescue_from Invoices::OperationErrors::PrepareRetryable,
            Invoices::OperationErrors::IntentNotPending,
            Invoices::OperationErrors::AdapterNotAvailable,
            with: :render_retryable_save
rescue_from Invoices::OperationErrors::ReconciliationRequired, with: :render_reconciliation_required
```

The request spec should prove the cleanup as well as the status. Check that:

- the save's intent is `failed`
- exactly one `abort` row exists
- after `DeliverInvoiceOperationJob.perform_now`, the abort row is delivered and nothing is left reserved or locked
- a retry is answered on its merits

If an intent is left pending, the retry gets the retryable answer again instead of its real answer.

## Why it matters

If you rescue inside the transaction, the exception never leaves it. The transaction commits instead of rolling back, so the `after_rollback` hook never runs. The user sees a polite "try again" answer, but the save leaves a pending intent and a held reservation behind. Every retry then fails, and nothing reports the leak.

## Evidence

- In PR #639, `app/controllers/concerns/error_handler.rb` adds `render_prepare_retryable`. Its comment says Rails runs the handler only after the exception has left the invoice transaction, so the save has already rolled back and its abort cleanup has run. PR #643 later renamed it `render_retryable_save` and added `render_reconciliation_required`, both mapped the same way.
- `spec/requests/api/v1/invoices/prepare_retryable_response_spec.rb` holds the claim lock on a second connection and sends a create. It then checks:
  - `Invoice.count` is unchanged
  - `InvoiceOperationIntent` states equal `["failed"]`
  - exactly one `InvoiceOperationOutboxItem` of kind `abort` exists, and it is delivered after `DeliverInvoiceOperationJob.perform_now`
  - `fake.reservations_for(entry.id)` is `[]` and `fake.entry_locked?(entry.id)` is false
  - a retry with the lock free answers `unprocessable_content` with "entry is on another invoice". A comment notes that a leftover pending intent would make the retry answer retryable instead.
