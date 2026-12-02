---
module: spec/support/timekeeping
date: 2026-12-02
problem_type: convention
component: testing_framework
severity: medium
audience: both
related_components:
  - invoices
  - timekeeping
tags:
  - arrange-owned-entries
  - ownership-states
  - reservations
  - spec-setup-order
applies_when:
  - A spec that runs in the legacy, timekeeping and rollback ownership states creates invoice lines on arranged entries
  - A spec helper arranges entries one at a time while it builds invoice lines
---

# Create every owned entry before the first invoice line

## Context

In these specs, the entry rows can live in one of three stores. Which one depends on the selected ownership state: legacy, timekeeping or rollback. `arrange_owned_entries` creates rows in whichever store owns entries in that state. In the timekeeping state, each call reloads the live Timekeeping store from the example's arranged rows. That reload drops any reservation that exists at the time. Invoice lines lock entries by creating reservations, so a second `arrange_owned_entries` call made after a line exists silently unlocks that line's entry.

The old helpers interleaved the two steps. For example, the old `locking_spec_mixed_line_entries` created a direct line first and then created the aggregate entry. That passes in the legacy state and gives a wrong `locked` value in the timekeeping state.

## Solution

In each example, create all its entries in one `arrange_owned_entries` call. Then build invoices, lines and `invoice_line_item_time_entry` links on the returned ids. Helpers take entry ids instead of creating entries:

```ruby
direct_entry_id, *aggregate_entry_ids = locking_spec_entries(3)
invoice = create(:invoice, company:, client:)
line = locking_spec_direct_line(invoice, direct_entry_id)
locking_spec_aggregate_line(invoice, aggregate_entry_ids)
```

When several `let!` blocks each need an entry, put them all in one `let!` that arranges every row and hands out ids by name. `spec/models/invoice_line_item_spec.rb` does this with `owned_entry_ids`.

## Why it matters

If a line's reservation disappears, the next lock or unlock assertion checks a different starting state than the one the example names. An example that should prove an unlock can then pass because the entry was never locked. The one-call order costs nothing in the legacy and rollback states, so use it everywhere.

## Evidence

PR #631 adds this rule as a comment in `spec/characterization/invoice_entry_locking_spec.rb`, `spec/characterization/entry_lookups_and_pdf_totals_spec.rb`, `spec/models/invoice_line_item_spec.rb` and `spec/services/analytics/team_productivity_analytics_spec.rb`. Each comment says that in the timekeeping state a later arrangement reloads the live store and would drop the reservations the lines made. The same PR rewrites `locking_spec_entry` as `locking_spec_entries(count)`, which makes one `arrange_owned_entries` call. It also changes `lookup_spec_allocated_lines` to take pre-arranged `entry_ids`. The deletion of reservations on reload comes from the PR's comments and its plan review. The diff does not show the reload code itself.
