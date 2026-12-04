---
module: timekeeping
date: 2026-12-04
problem_type: design_pattern
component: service_layer
severity: medium
audience: both
related_components:
  - timekeeping_service
tags:
  - reference-facts
  - version-conflict
  - concurrency
  - billable-project
  - entry-writer
applies_when:
  - An owner reads reference facts before it takes the row lock and checks a rule against the locked row
  - A rule reads a value an update leaves unchanged, such as the stored project
---

# Answer version_conflict when the locked row names a value the facts never read

## Context

PR #681 adds the rule that an unbilled entry cannot sit on a non-billable project (S3). Both entry owners now check it on the values the row will hold after the write: `Timekeeping::EntryWriter` after cutover, and `Timekeeping::LocalOwner` after a rollback. A note-only update leaves the project unchanged, so the owner must know the stored project's billable flag too. It reads that flag from company-scoped reference facts, and the update now asks for the stored `project_id` as well. That read happens without a lock and before the row lock. So another writer can move the row to a different project in between.

## Solution

Under the lock, the owner reads the committed project in one of three ways:

1. The project is listed in the facts' `projects`. Its `billable` flag decides the rule.
2. The project is listed in `missing_project_ids` (deleted, or not held by this company). It counts as not billable, the same way the legacy model reads a missing project.
3. The project is in neither list. The row moved after the facts were read. The owner answers `version_conflict` (409) and writes nothing, so the client's retry reads fresh facts.

The owner never guesses the flag for case 3. `value_refusal` in both owners puts the check before the shared `TimekeepingRules::EntryDecision.values` call.

## Why it matters

Reading "not in the facts" as "not billable" looks like the safe default, and it matches case 2. But under a concurrent move between two billable projects, a valid note-only update would get a 422. A retry would hit the same 422 if the facts were still stale. A 409 tells the client to retry, and the retry decides on current data. The same reasoning holds for any rule that checks a locked row against facts read before the lock. The issue with this change came from the review of its plan: the first design read case 3 as not billable.

## Evidence

- PR #681 adds `value_refusal` to `timekeeping/app/services/timekeeping/entry_writer.rb` and to `app/services/timekeeping/local_owner.rb`. Each returns `version_conflict` when the committed `project_id` is in neither `projects` nor `missing_project_ids`.
- `timekeeping/app/services/timekeeping/entry_command.rb` adds `stored_project_id`, and `local_owner.rb` adds `stored_project_id` to `reference_facts`. Both read the stored project without a lock, scoped by company.
- `contracts/timekeeping/entry_api.yml` (rule `unbilled_non_billable_project`) states that a move after the facts were read answers `version_conflict` and changes nothing.
- `timekeeping/spec/services/timekeeping/entry_writer_spec.rb` ("answers version_conflict, never 422, when the row moved to a project the facts did not ask about") and `spec/services/timekeeping/local_owner_spec.rb` ("answers version_conflict for a note-only update whose row moved to a project the facts never read") move the row before the lock. Both expect 409 and no write.
