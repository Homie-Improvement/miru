---
module: invoices
date: 2026-12-02
problem_type: design_pattern
component: service_layer
severity: medium
audience: both
related_components:
  - api_layer
  - timekeeping
tags:
  - reconciliation
  - operation-coordinator
  - intent
  - prepare
  - save-reconciliation
applies_when:
  - A reservation prepare answer is terminal (`committed` or `aborted`) instead of `prepared`
  - Code outside the outbox needs a decision from the save_reconciliation table
---

# Reconcile a terminal prepare answer through the shared table, and return without settling

## Context

An invoice save asks the reservation store to prepare its time entries. Usually the store answers `prepared`. It can also answer with a finished state: `committed` or `aborted`. Then the save has to decide whether it already succeeded, already failed, or does not match.

The pair rules live in one table, `save_reconciliation`, in `contracts/timekeeping/reservations.yml`. `Invoices::SaveReconciliation` is the code that reads that table. Each rule pairs the store's answer with the save's intent row, which is the save's own record of its operation. Before PR #645, `Invoices::OperationCoordinator` skipped the table and always raised `ReconciliationRequired`.

## Solution

- Send both terminal answers to one `:reconcile` route in `PREPARE_ROUTES`. Ask `SaveReconciliation.call(remote_state:, intent_state:)` for an outcome name. Then turn that name into an action with `fetch` on a frozen hash:

  ```ruby
  RECONCILED_ROUTES = {
    "existing_success" => :existing_success,
    "save_failed" => OperationErrors::SaveFailed,
    "reconciliation_error" => OperationErrors::ReconciliationRequired
  }.freeze
  ```

  Never copy the pair rows into the coordinator. Because the hash is read with `fetch`, an unknown outcome name raises an error. It never passes as success.
- Read the intent after prepare answers. Use `intent_scope(request).pick(:state)`, keyed on `company_id`, `invoice_id` and `operation_id`. Recovery can fail a pending intent while the request is in flight. A missing row reads as `nil` and gets the table's fallback outcome.
- On `existing_success`, return the prepare outcome right away: `return outcome if raise_unless_prepared!(request, outcome) == :existing_success`. Do not call `settle`. `settle` moves the intent to `committed` only while it is still pending. The intent is already finished, so that guarded update cannot run. The table also says nothing changes on this pair.
- Give the `save_failed` outcome its own error, `SaveFailed`, outside `Retryable`. The API answers it with its own 409 and reason `save_failed`. Every other pair still raises `ReconciliationRequired`. That includes a still-pending intent beside either terminal answer.

## Why it matters

Treating a `committed` answer like `prepared` sends the save down a commit path that needs a pending intent. Copying the pair rules into the save path gives the rules two homes, so one can change without the other. A lookup that leaves out the company or invoice is also unsafe. Another company's intent, or another save of the same invoice, could then make a pending save count as success.

One trade-off is easy to miss. `existing_success` writes nothing itself. Even so, returning success lets the caller's open invoice transaction commit whatever the caller already changed. The pull request lists this as a concern for review.

## Evidence

- PR #645, `app/services/invoices/operation_coordinator.rb`: `PREPARE_ROUTES` sends `committed` and `aborted` to `:reconcile`. `reconciled_route` reads `intent_scope(request).pick(:state)` and calls `SaveReconciliation.call`. Then it runs `RECONCILED_ROUTES.fetch(reconciled.fetch("outcome"))`. `call` returns early on `:existing_success`, before `settle`. `intent_scope` keys on `company_id`, `invoice_id` and `operation_id`.
- PR #645, `app/services/invoices/operation_errors.rb`: this file adds `SaveFailed < StandardError` with the default message `save_failed`.
- PR #645, `app/controllers/concerns/error_handler.rb`: `render_save_failed` answers 409 with reason `save_failed` and no Retry-After.
- PR #645, `spec/services/invoices/operation_coordinator_spec.rb`:
  - A committed answer with a committed intent returns state `committed`. It writes no outbox row or holding, makes no commit call, and keeps the caller's change. This is context "more tests 10".
  - Another company's intent with the same operation id never decides the outcome. This is "more tests 12".
  - An earlier committed save of the same invoice does not make a pending save succeed. This is "more tests 18".
  - A failed intent raises `SaveFailed` only beside `aborted`. Beside `committed`, it stays `ReconciliationRequired`. This is "more tests 17".
  - An `aborted` answer with a pending intent raises `ReconciliationRequired` and records one abort row.
