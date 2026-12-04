---
module: timekeeping reservations
date: 2026-12-04
problem_type: design_pattern
component: service_layer
severity: high
audience: both
related_components:
  - api_layer
  - authentication
tags:
  - invoice-ownership
  - admit
  - uncommitted-save
  - tenant-check
applies_when:
  - A service route is called from inside a monolith save before the invoice row commits
  - A new read-only route copies the ownership check of a route that stores rows
---

# Check only foreign holders in a read-only check that runs before the invoice commits

## Context

The sent-invoice save calls the reservations `admit` route inside its own transaction. When the invoice is new, its row has not committed yet, and nothing has written an intent for it. Timekeeping's ownership check, `InvoiceOwnership.owned?`, proves ownership from the monolith's reference endpoint or a stored `InvoiceOperation`. During that save it finds neither, so it answers `not_found`. The client turns that into a retryable outcome, and the boundary rolls back the save. As a result, a sent invoice created with entry lines could not be saved at all.

`prepare` can keep the strict check because it stores an operation. `admit` stores no reservation, operation or receipt.

## Solution

Give each route that names an invoice its own check, held in a table:

```ruby
INVOICE_CHECKS = { prepare: :invoice_owned, admit: :invoice_not_held_by_another }.freeze
```

`not_held_by_another?` refuses only an id the reference endpoint lists as held by another company:

```ruby
holders = ReferenceClient.configured.invoice_holders(company_id:, invoice_ids: [invoice_id])
!holders.foreign_ids.include?(invoice_id)
```

The monolith's `LocalOwner` gets the same check through `OwnedInvoices.held_by_others`. The contract states it as the rule `admit_invoice_holder`.

This is safe only together with `admit_writes_nothing`. If the route ever starts storing rows, the strict ownership check must come back.

## Why it matters

A read-only check looks like it should copy the strictest check of its sibling route. But a check that a save calls before its own commit cannot see what that save is creating. Copying the strict check breaks every new record and still passes tests that set up the invoice beforehand. Refusing only another company's id keeps tenants apart, and it is enough because nothing is written.

## Evidence

PR #699:

- `timekeeping/app/services/timekeeping/invoice_ownership.rb` adds `not_held_by_another?`, and its comment says why the company's own claim cannot be proven during the save.
- `timekeeping/app/services/timekeeping/reservation_operations.rb` and `app/services/timekeeping/local_owner/reservation_operations.rb` replace `OWNER_CHECKED_ROUTES` with `INVOICE_CHECKS`.
- `app/services/timekeeping/local_owner/invoice_ownership.rb` adds the monolith's `not_held_by_another?`.
- `contracts/timekeeping/reservations.yml` adds the rules `admit_writes_nothing` and `admit_invoice_holder`.
- `timekeeping/spec/requests/v1/reservations_admit_spec.rb` ("admit naming an invoice id no company holds yet admits the entry, where prepare answers not_found") and `spec/services/timekeeping/local_owner_reservations_spec.rb` pin both answers. The same files keep a check that an invoice another company owns is refused `not_found`.
