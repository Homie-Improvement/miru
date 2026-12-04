---
module: generate_invoice
date: 2026-12-04
problem_type: convention
component: service_layer
severity: high
audience: both
related_components:
  - timekeeping
  - entry_reader
tags:
  - in-memory-filtering
  - where-hash
  - type-casting
  - owner-reads
applies_when:
  - A where-hash built for ActiveRecord is evaluated against loaded or unsaved records in Ruby
  - Filter values come from request params as strings or from a date-range helper as times
  - An exclusion list grows with the account's history
---

# Cast where-hash values through the attribute type when filtering records in memory

## Context

Invoice candidate selection used to pass its where-hash straight to `TimesheetEntry.where`. Now it reads entries from whichever store owns them, and Timekeeping returns unsaved records that SQL cannot filter. So the same hash is checked in Ruby.

In SQL, the database and ActiveRecord cast every value to the column type for you. In Ruby they do not. `"5" == 5` is false, and a `Range` of times does not `cover?` a `Date`. The `team_member` and `selected_entries` params arrive as strings, and the `week` date range ends are time values while `work_date` is a date. A naive matcher drops valid entries without any error.

The exclusion list `id: { not: filtered_ids }` also changed size. It now holds every entry id on any kept invoice of the company, so it grows with history. Re-casting and scanning it once per entry costs entries times invoiced ids.

## Solution

Turn each condition into a test once per request, before reading any entry:

- Look up the type once with `TimesheetEntry.type_for_attribute(attribute.to_s)` and cast with `type.cast(value)`.
- Cast both ends of a `Range`, keeping `exclude_end?`, so a time range becomes a date range as the SQL comparison did.
- Cast an `Array` once into a `Set` and test with `include?`.
- Treat `nil` as `nil?`, a scalar as equality, and `{ not: ... }` as the negated test.

The change keeps these rules as a small table, `VALUE_MATCHERS`, plus `SCALAR_MATCHER`, in `app/services/generate_invoice/new_line_items_service.rb`. `entry_tests` builds the tests and `search_timesheet_entries` applies them with `tests.all?`.

Test each casting case with values in the shape the request really sends: string ids, and a named week checked at its first, middle and last day plus the day after.

## Why it matters

Without the cast, the picker quietly hides billable work: a team-member filter returns nothing, and a week filter loses entries inside the week. Without compiling once, a long-lived company's picker slows until it times out, which stops invoicing. Both failures pass a test that uses integer ids and date literals.

## Evidence

- PR #676, `app/services/generate_invoice/new_line_items_service.rb`: `VALUE_MATCHERS`, `SCALAR_MATCHER`, `entry_tests` and `value_test` cast through `TimesheetEntry.type_for_attribute` and build the `Array` test as a `Set`.
- PR #676, `spec/services/generate_invoice/new_line_items_service_spec.rb`: examples "filters by a team member given as a string", "leaves out selected entries given as strings", and the `date_range: "week"` examples for the legacy store and for owner-only entries.
- The review of PR #676 found the per-entry re-cast and scan. After the fix, a runner check of `entry_tests` with 20,000 entries against 20,000 excluded string ids ran in 0.01 seconds, and a week range with time ends returned `[true, true, false]` for 03-02, 03-08 and 03-09.
