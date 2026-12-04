---
module: timekeeping
date: 2026-12-04
problem_type: design_pattern
component: timekeeping_handoff
severity: high
audience: both
related_components:
  - pdf_generation
  - financial_snapshot
tags:
  - handoff
  - abort
  - recovery
  - money-snapshot
applies_when:
  - Adding work to a handoff step that the abort path also runs
  - A new check needs an external service such as a browser
---

# Keep handoff abort independent of dependencies added for forward checks

## Context

`Timekeeping::Handoff::Runner#settle` (step 2) settles admitted operations, then takes the money baseline with `take_money`. Billing writes stay refused from step 2 until the flip. An abort repeats `settle` before it reopens admission.

PR #691 made the money snapshot print every invoice in Chrome. Before that, the snapshot read stored values only. Now a printer failure during the first snapshot left `handoff_step` at `close_admission`. The abort then ran `settle` again, hit the same printer failure, and could not reopen billing writes.

## Solution

Skip the baseline on the abort path. An abort never reconciles, so it does not need the baseline:

```ruby
def abort_handoff(owed)
  @aborting = true
  ...

def settle
  settle_integration.settle!(generation: @generation)
  return if @aborting
  ...
```

The settle work that the abort needs still runs. Only the forward-only check is skipped.

## Why it matters

Recovery must need fewer things than the forward path, never more. When you add a check to a shared step, ask whether abort or resume also runs it. If the check calls a browser, a network service or anything else that can be down, an outage of that service turns into an outage of billing.

## Evidence

- PR #691, `lib/timekeeping/handoff/runner.rb`: `abort_handoff` sets `@aborting = true`, and `settle` returns before `take_money` when it is set. The comment says a printing failure must not stop an abort from reopening billing writes.
- `spec/lib/timekeeping/handoff/runner_abort_without_printer_spec.rb` makes `PdfGeneration::InvoiceTextPrinter.open` raise `IOError`, interrupts after close admission, then aborts. It expects `handoff_step` to be `nil` and the owner to be `monolith`.
- The author reported that this spec failed with `IOError "printer unavailable"` with the guard removed, and passed with it.
