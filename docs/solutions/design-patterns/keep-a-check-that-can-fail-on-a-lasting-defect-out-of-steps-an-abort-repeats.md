---
module: timekeeping-handoff
date: 2026-12-04
problem_type: design_pattern
component: service_layer
severity: high
audience: both
related_components:
  - lib/timekeeping/handoff/runner.rb
  - app/services/timekeeping/printed_totals_check.rb
  - lib/tasks/timekeeping.rake
tags:
  - handoff
  - abort
  - billing-fence
  - reconcile
  - settle
applies_when:
  - Adding a check that can raise to a Timekeeping handoff step
  - A check fails on a condition that stays true until someone fixes code, such as a broken invoice template
---

# Keep a check that can fail on a lasting defect out of handoff steps that an abort repeats

## Context

A Timekeeping handoff (cutover, rollback, re-cutover) closes billing writes on the outgoing owner at the settle step. Billing stays closed until the flip, or until an abort reopens it. Abort is the operator's way out, but it first finishes some unfinished steps, and an unfinished settle is one of them.

The new printed-totals check (`Timekeeping::PrintedTotalsCheck.verify!`) raises when an invoice PDF prints a wrong total. A broken template makes it raise every time until the template is fixed. The first design put the check inside the money snapshot that settle takes (`take_money`). Then a broken template makes settle raise, abort repeats settle, abort raises too, and billing stays closed with no way to reopen it.

## Solution

Put a check that can keep failing in a step that abort does not repeat, and still before the flip. In `lib/timekeeping/handoff/runner.rb`, `reconcile` calls `verify_printed_totals` before `Reconciliation.run`. `FinancialSnapshot.take` stays free of the check, so settle and an abort's repeat of settle cannot fail on a template bug.

When you add any new raising check to the handoff:

1. Ask whether its failure can last across retries (a code or template defect, a missing binary). If yes, keep it out of every step an abort finishes.
2. Prove it with a spec that leaves the defect in place, runs the handoff to the failure, then runs `abort: true`, and asserts that the outgoing admission admits again, not only that `handoff_step` is cleared. Clearing the row and reopening billing are separate operations.
3. Make the operator's task report it cleanly: `run_timekeeping_handoff` in `lib/tasks/timekeeping.rake` now rescues `Timekeeping::PrintedTotalsCheck::Mismatched` beside `Runner::Refused`.

One cost stays open: the check prints every invoice while billing is closed, and a broken template is found only after billing closed. A pre-flight run before admission closes would avoid that, but it changes the stop-at-reconcile-then-abort contract, and it was left for the owner to decide.

## Why it matters

A handoff that can neither go forward nor abort leaves clients unable to bill until a developer ships a fix. The failing check is correct; only where it sits makes it harmful. Reviewers should read every new `raise` in the runner against the abort path, not only against the forward path.

## Evidence

- PR #678, `lib/timekeeping/handoff/runner.rb`: the comment on `verify_printed_totals` says it runs in reconcile and not in `take_money` because an abort repeats an unfinished settle, and a settle that raised on a broken template would leave billing fenced with no way to abort. `reconcile` calls `verify_printed_totals` before `Reconciliation.run`.
- PR #678, `spec/lib/timekeeping/handoff/runner_spec.rb`: the example "a wrong printed grand total stops the cutover before the flip, a resume fails again without raising the generation, and an abort still clears the handoff" keeps the broken template in place, expects `Mismatched` twice, then aborts and asserts `monolith_admission.calls` includes `[:admit, 2]` and `handoff_step` is nil.
- PR #678, `spec/services/timekeeping/financial_snapshot_spec.rb`: under the broken template, `take` returns a snapshot equal to the baseline while `verify!` raises, which keeps the snapshot settle needs from failing.
- PR #678, `lib/tasks/timekeeping.rake`: the rescue list now includes `Timekeeping::PrintedTotalsCheck::Mismatched`.
- Verification step, not shown by this change: read `ABORT_COMPLETES` in `lib/timekeeping/handoff/steps.rb` to confirm which steps an abort finishes before placing a new check.
