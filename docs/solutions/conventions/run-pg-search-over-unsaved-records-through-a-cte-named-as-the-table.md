---
module: generate_invoice
date: 2026-12-04
problem_type: convention
component: service_layer
severity: medium
audience: both
related_components:
  - timesheet_entry
  - timekeeping
tags:
  - pg-search
  - full-text-search
  - search-order
  - owner-reads
applies_when:
  - Records to search have no row in the table the pg_search scope reads
  - Search results must keep stemming, prefix matching and rank order
---

# Run pg_search over unsaved records through a CTE named as the table

## Context

`TimesheetEntry.pg_search` gives the note search English stemming, prefix matching and a rank order. In PR #676, candidates can come from Timekeeping before the relay writes their `timesheet_entries` rows. The scope reads that table, so it cannot see them. A hand-written word match in Ruby would drop stemming: "meetings" would stop matching "Client meeting".

## Solution

Keep the scope as the one search rule, and give it the candidates instead of the table. A common table expression (a named subquery in a `WITH` clause) that takes the table's name shadows the real table for that query:

```ruby
rows = entries.map do |entry|
  ApplicationRecord.sanitize_sql_array(["(?::bigint, ?::text)", entry.id, entry.note.to_s])
end
candidates = Arel.sql("SELECT * FROM (VALUES #{rows.join(', ')}) AS candidates (id, note)")
TimesheetEntry.unscoped.with(timesheet_entries: candidates).pg_search(term).pluck(:id)
```

Skip the query when there are no candidates. Sanitize every value, because the notes are user text.

Then rebuild the list in the order the scope returned, not the order the candidates had:

```ruby
entries_by_id = entries.index_by(&:id)
note_search_ids(entries, search_term).filter_map { |id| entries_by_id[id] }
```

If the scope's SQL later needs another column, add it to the `VALUES` list rather than changing the scope.

## Why it matters

Intersecting the matched ids with a Set looks equivalent, but keeps the source order and loses relevance order. Review caught exactly that: for notes "meeting" (id 1) and "meeting meeting meeting" (id 2), the scope ranked `[2, 1]` while the first version returned `[1, 2]`. Tests that check only which ids match would not see it.

## Evidence

- PR #676, `app/services/generate_invoice/new_line_items_service.rb`: `note_search_ids` builds the `VALUES` common table expression named `timesheet_entries`, and `search_timesheet_entries` rebuilds results in the scope's order.
- PR #676, `spec/services/generate_invoice/new_line_items_service_spec.rb`: "keeps the stemmed note search so meetings matches a note about a meeting", "keeps the stemmed note search for entries that only the owner holds", and "lists owner-only search matches best match first, as the search ranks them".
- The review answer in PR #676 records the runner check: `candidate_ids: [1, 2]` before the order fix, and `[2, 1]` for both the scope and the candidates after it.
