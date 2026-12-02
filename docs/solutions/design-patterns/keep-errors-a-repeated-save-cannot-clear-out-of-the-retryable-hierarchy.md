---
module: invoices
date: 2026-12-02
problem_type: design_pattern
component: service_layer
severity: medium
audience: both
related_components:
  - api_layer
tags:
  - error-handling
  - retryable
  - rescue-from
  - reconciliation
  - invoice-save
applies_when:
  - Adding or re-parenting a class in Invoices::OperationErrors
  - Mapping an invoice save error to an HTTP answer in ErrorHandler
  - Writing a rescue of Invoices::OperationErrors::Retryable
---

# Keep errors a repeated save cannot clear out of the Retryable hierarchy

## Context

`Invoices::OperationErrors::Retryable` promises that the same save will work if it is tried again later. Its subclasses `PrepareRetryable`, `IntentNotPending` and `AdapterNotAvailable` keep that promise. A busy claim lock, an intent that recovery already failed, or a missing adapter can each clear on their own.

`ReconciliationRequired` was also a `Retryable`, but it does not keep the promise. The coordinator raises it when the entry store answers prepare with `committed` or `aborted`, which is the state of an earlier save, and that answer does not match the save's own intent. Since PR #645, the two matching pairs end differently: `committed` with a committed intent returns success, and `aborted` with a failed intent raises `SaveFailed`, which is also outside `Retryable`. See `reconcile-a-terminal-prepare-answer-through-the-shared-table-and-return-without-settling.md`. Every save sends a new operation id, so sending the same save again meets the same mismatch. Any `rescue Retryable` or `rescue_from Retryable` would have told the caller "try again shortly" for an error that a retry never fixes.

## Solution

Place an error class by one question: does repeating the same request clear it?

- Yes: subclass `Retryable` and map it to the shared 503 answer. In `app/controllers/concerns/error_handler.rb` that is `render_retryable_save`, which sends `Retry-After` and the generic `prepare_retryable` body.
- No: subclass `StandardError`, not `Retryable`. Give it its own handler with a fixed reason and a message that says what the caller must do instead.

PR #643 does this for `ReconciliationRequired`:

```ruby
class ReconciliationRequired < StandardError
```

```ruby
rescue_from Invoices::OperationErrors::ReconciliationRequired, with: :render_reconciliation_required

def render_reconciliation_required(_exception)
  render json: { errors: I18n.t("errors.reconciliation_required"), reason: RECONCILIATION_REQUIRED_REASON },
         status: 409
end
```

The answer is 409, has no `Retry-After` header, and its text asks the caller to reload the invoice and check it. It never reads `exception.message`, so no ids or store state reach the caller.

Before you move a class out of `Retryable`, search `app/` and `lib/` for code that rescues `Retryable`. Moving the class changes what that code catches.

## Why it matters

The parent class is what any broad rescue uses to decide how to answer. If a class sits under the wrong parent, a later `rescue_from Retryable` sends retry guidance. Clients then loop on a save that cannot succeed, and the mismatch never gets a human look. Keeping the hierarchy true also lets one handler cover every real retryable error. In PR #643 one `rescue_from` line covers three classes, and no new 503 handler was needed.

The design document `docs/architecture/timekeeping-soa.md` (section 9.2) still calls this case "a retryable reconciliation error". The PR body records that difference: issue #640 states that a plain retry cannot clear it, and the code follows the issue.

## Evidence

- PR #643, `app/services/invoices/operation_errors.rb`: `ReconciliationRequired` changes from `< Retryable` to `< StandardError`. Its new comment says every save sends a new operation id, so repeating the save does not clear the mismatch.
- PR #643, `app/controllers/concerns/error_handler.rb`: `PrepareRetryable`, `IntentNotPending` and `AdapterNotAvailable` share `render_retryable_save` (503). `ReconciliationRequired` gets `render_reconciliation_required` (409, reason `reconciliation_required`).
- PR #643, `config/locales/en.yml`: adds `reconciliation_required`, which asks the caller to reload the invoice and check it.
- PR #643, `spec/services/invoices/operation_errors_spec.rb`: checks that `ReconciliationRequired` is a `StandardError` and not a `Retryable`, and that the other two stay `Retryable`.
- PR #643, `spec/requests/api/v1/invoices/operation_error_responses_spec.rb`: checks that create and update answer 409 with no `Retry-After` header and no "try again shortly" text. It checks that the same 409 comes back when the update is sent twice. A real-path example has prepare answer `committed` and gets the 409.
