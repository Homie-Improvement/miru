---
module: timekeeping
date: 2026-12-03
problem_type: design_pattern
component: timekeeping_gateway
severity: medium
audience: both
related_components:
  - timekeeping_local_owner
  - api_controllers
tags:
  - idempotency
  - replay
  - fingerprint
  - archived-project
  - type-cast
applies_when:
  - Moving an idempotent replay ahead of a lookup that resolves a request id into a record
  - A stored receipt fingerprint was built from a resolved record's id
---

# Cast the request id into a replay fingerprint built before the reference is resolved

## Context

A same-key retry should get its stored answer even after something it named has changed. In `Timekeeping::Gateway#update`, the prepared store used to resolve the project first, because `update_identity` needed `project.id`. The controllers resolve with `projects.kept.find`, so a retry after the project was archived answered 404 instead of the committed answer.

The fix moves `replay_committed` ahead of `resolve_target.call`. That forces the fingerprint (the identity a stored receipt is compared against) to be built from the request's own `project_id`, before any record exists. Two traps come with that move.

## Solution

1. Build the fingerprint from the request value, cast to the type the resolved record's id had. Receipts written earlier stored `project.id` as an Integer, while a request sends `"42"`. `update_identity` now stores `ENTRY_ID_TYPE.cast(project_id)`, and `update_body_from_answer` rebuilds the forwarded body the same way. Without the cast, an old receipt and a correct retry disagree, and the retry is refused as `idempotency_key_reused`.
2. Use the same identity for the write that stores the receipt and for the replay that reads it, so there is one value, not two that must stay in step.
3. Keep the lookup for every request with no stored answer. Only a receipt hit may skip it. A fresh write on an archived or foreign project must still be refused by the lookup.
4. Pin the moved lookup with regression guards that pass before and after the reorder: a new key on an archived project raises from the lookup block and writes nothing; a new key with a non-numeric id reaches the block. These are the only tests that fail if a later edit skips the block on a miss.

A stored key retried with a different project id does not reach the lookup. The receipt is found by company, actor, operation and key, and the fingerprint mismatch refuses it as a reused key. That refusal now stands in for the lookup's company check on retries.

This was seen on the prepared store and on receipts the prepared store kept after a re-cutover. An update Timekeeping committed itself now follows the same rule: `timekeeping_update` looks the entry up, then sends a replay-only `PATCH` (`replay_timekeeping_update`) before the project resolves and before the edit policy runs, so its retry replays after the project was archived too.

## Why it matters

A test that stores and retries with the same id shape passes even without the cast, so the mismatch only appears for live receipts written before the reorder. And once the lookup moves later, nothing but the guards proves a receipt miss still checks the reference before writing.

## Evidence

- PR #661, `app/services/timekeeping/gateway.rb`: `update` now calls `replay_committed` with `update_identity(project_id:, attributes:)` before `target = resolve_target.call`. `update_identity` stores `"project_id" => ENTRY_ID_TYPE.cast(project_id)`, and its comment says this keeps receipts stored with a resolved project matching. `update_body_from_answer` takes `project_id:` and casts it the same way.
- PR #661, `spec/services/timekeeping/gateway_spec.rb`, context "more tests 56": the first update passes `project:` (a record); after `project.discard` the retry passes `requested_project_id: project.id.to_s` and replays with the row unchanged.
- PR #661, `spec/services/timekeeping/gateway_spec.rb`, context "more tests 49": a stored key retried with another company's project, another same-company project, or `"not-a-project"` raises `Timekeeping::EntryWriteClient::Rejected`, and the resolve block is never called.
- PR #661, `spec/services/timekeeping/gateway_spec.rb`, context "more tests 72": new-key updates on an archived project or with `"not-a-project"` raise `ActiveRecord::RecordNotFound` from the block. The review notes for this pull request record that these pass on the base code and fail when the block is skipped.
- `app/controllers/api/v1/timesheet_entry_controller.rb`: the `update` comment states that every owner replays a committed update before the project resolves.
