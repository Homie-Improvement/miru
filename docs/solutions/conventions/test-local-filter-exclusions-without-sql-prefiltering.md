---
module: timekeeping
date: 2026-12-04
problem_type: convention
component: testing_framework
severity: medium
audience: both
related_components:
  - entry_reader
  - generate_invoice
tags:
  - owner-reads
  - in-memory-filtering
  - query-narrowing
  - regression-tests
applies_when:
  - A service filters records after a database query has already applied the same conditions
  - Another supported store supplies records without that database filtering
---

# Test local filter exclusions without SQL prefiltering

## Context

A passing database-backed example does not prove that a later in-memory predicate rejects unwanted records. The query can remove those records before the predicate sees them.

Invoice candidate selection has this distinction. `EntryReader.list_for_projects` applies `narrow_to` through SQL for the legacy and prepared stores. Its Timekeeping branch instead fetches company entries and restricts them to the requested projects. The invoice service must apply the remaining conditions itself.

The legacy week-filter example therefore proves that eligible dates survive the local predicate. It does not prove that the predicate rejects dates outside the week. SQL has already removed those dates.

## Solution

Keep a separate example that supplies records without database narrowing. For this service, use Timekeeping as owner and create entries that have no `timesheet_entries` projection rows.

Supply entries on the week's first and last day, plus the days immediately before and after. Request `date_range: "week"` and assert the exact offered IDs:

```ruby
expect(offered_ids).to contain_exactly(first_day, last_day)
expect(offered_ids).not_to include(day_before, day_after)
```

Also assert that none of these IDs exists in the projection. That prevents the example from silently becoming another database-backed test.

When consolidating tests across stores, preserve this difference in what reaches the predicate. Shared implementation code does not make these examples interchangeable.

## Why it matters

A predicate that accepts every date can pass the legacy example because SQL still supplies the correct subset. The same defect would offer out-of-period work when Timekeeping supplies the entries. Testing the path without SQL narrowing protects that rejection behavior directly.

## Evidence

- PR #676, `app/services/timekeeping/entry_reader.rb`: the legacy and prepared branches apply `.where(narrow_to)`. The Timekeeping branch hydrates a company-wide response without those request conditions.
- PR #676, `app/services/generate_invoice/new_line_items_service.rb`: `search_timesheet_entries` applies the compiled conditions to the reader's returned entries.
- PR #676, `spec/services/generate_invoice/new_line_items_service_spec.rb`: the owner-only week example checks both included boundaries, both adjacent excluded dates, and absence of projection rows. The recorded verification command, `SPEC_OPTS= bundle exec rspec spec/services/generate_invoice/new_line_items_service_spec.rb`, returned 13 examples and 0 failures.
