---
module: invoices
date: 2026-12-02
problem_type: design_pattern
component: service_layer
severity: high
audience: both
related_components:
  - timekeeping
tags:
  - reservation-boundary
  - admit
  - routing-table
  - claim-lock
  - retryable
applies_when:
  - A reservation adapter or client gains a new answer state or reason, such as retryable `claim_lock_busy`
  - A caller decides success by checking for one failure state instead of listing its success states
---

# Route reservation answers by their success state, so a new retryable answer cannot commit

## Context

`Timekeeping::ReservationClient#admit` checks a sent invoice's new entries against claims held by other invoices. It used to wait for each entry's claim lock. To stop two saves from deadlocking on each other's locks, it now tries the locks without waiting and answers `retryable` with `claim_lock_busy` when another transaction holds one.

The caller, `InvoiceChange#admit` in `app/services/invoices/reservation_boundary.rb`, used to do this:

```ruby
outcome = adapter.admit(request(entries: admitted_entries, disposition: ACTIVE))
raise OperationErrors::Refused.new(outcome) if outcome.state == "refused"
```

That check was safe only while admit could answer `prepared` or `refused`. With the new answer, a `retryable` outcome falls through as success. The save then commits the sent invoice's new lines although no claim check ran on them.

The same hole already existed: `Invoices::PreparedReservations#admit` answers `retryable` `stale_generation` during a handoff, and the old check let that save commit too.

## Solution

List the states that count as success, and raise on everything else. The boundary now keeps a frozen table beside the billing one and shares one small routing function with it:

```ruby
ADMIT_ROUTES = {
  "prepared" => :admitted,
  "refused" => OperationErrors::Refused
}.freeze

def raise_unless_routed!(outcome, routes, success:)
  route = routes.fetch(outcome.state, OperationErrors::PrepareRetryable)
  return if route == success
  ...
end
```

A state not in the table becomes `PrepareRetryable` carrying the outcome's reason. The raise rolls back the outer invoice transaction, which also releases every claim lock the save took.

When you add a new answer state or reason to any reservation adapter, check every caller of that method. Do not only update the callee and its specs.

## Why it matters

A check of the form "raise if it failed" silently turns every future answer into success. Here that means a sent invoice gains billed lines that were never checked against other invoices, which is a data error, not a crash. Nobody sees it in the callee's specs, because the callee answers correctly.

The cost of the allow-list: an unknown state now fails the save instead of passing. That is a visible, retryable error, so it is the better default. It is also a behaviour change for existing answers: a `stale_generation` admit during a handoff now rolls the save back instead of committing.

## Evidence

- PR #642 changes `app/services/invoices/reservation_boundary.rb`: it adds `ADMIT_ROUTES`, `raise_unless_admitted!` and `raise_unless_routed!`, and replaces the refused-only check in `InvoiceChange#admit`.
- The same pull request changes `app/services/timekeeping/reservation_client.rb` so `admit` returns `retryable(CLAIM_LOCK_BUSY_REASON)` when `@claim_check.conflicts(request)` returns nil.
- `spec/services/invoices/reservation_boundary_spec.rb` example "raise_unless_admitted! lets only prepared through, refuses refused, and raises PrepareRetryable with the reason for every other answer" pins the table, including `stale_generation`, a reasonless `retryable`, `committed` and `aborted`.
- The same file's example "a sent invoice save whose admit answers retryable claim_lock_busy or stale_generation raises PrepareRetryable with that reason and persists no new line" shows the save rolls back and no `InvoiceLineItem` is stored.
