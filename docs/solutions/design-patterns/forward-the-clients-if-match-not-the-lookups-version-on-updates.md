---
module: timekeeping
date: 2026-12-04
problem_type: design_pattern
component: service_layer
severity: high
audience: both
related_components:
  - api_layer
tags:
  - if-match
  - optimistic-concurrency
  - version-conflict
  - gateway
  - cutover
applies_when:
  - A gateway looks up an entry and then forwards a write for it to the store that owns it
  - A write path compares a client-sent version with the stored version
---

# Forward the client's If-Match, not the lookup's version, on updates

## Context

The main app's `Timekeeping::Gateway` looks up an entry before it forwards an update to the store that owns it. `forward_update` in `app/services/timekeeping/gateway.rb` used to send `version: found.version`, the version that lookup had just read. That version always matches what the owner stores at that moment. So the owner's version check always passed, and a client that had edited an older copy overwrote a newer change with 200. The sibling path, `local_update`, already sent `context.if_match || found.version`. Only the forwarded path dropped the header.

## Solution

Send the request's own If-Match. Fall back to the lookup's version only when the client sent none:

```ruby
version: context.if_match || found.version,
```

Three rules come with it:

- A 409 from the owner goes back to the client. The gateway must never resend the write with `found.version`, because that resend is the same overwrite in another form.
- Pass a value that is not a version (`"abc"`, `"*"`) through unchanged. Every owner then refuses it the same way through the shared `TimekeepingRules::EntryDecision.version`.
- Replay a stored idempotency receipt before the version check runs. Otherwise a retry of an update that already committed gets a 409 instead of its stored answer.

The legacy store (before cutover) now checks If-Match with the same shared function, in `legacy_update`. Its version column never rises, because the first cutover loads legacy rows expecting version 0. So the legacy check refuses only a version the row does not hold. A stale client that sends `0` is still saved, and a dedicated example pins that limit. Closing it would mean changing the cutover loader.

## Why it matters

When you add a new forwarding path, the lookup's version is the obvious value to send, and single-writer tests all pass with it. The damage shows only when a second writer changes the row between the client's read and its write. Then the newer change is lost without any error. Any path that turns a client's conditional write into a remote call has this same risk. Forwarded deletes still send `found.version`: the plan for this change lists that as follow-up work.

## Evidence

- PR #681 changes `forward_update` in `app/services/timekeeping/gateway.rb` from `version: found.version` to `version: context.if_match || found.version`. It also adds `legacy_version_matches?`, which raises `EntryWriteClient::Conflict` inside `legacy_update`.
- `spec/services/timekeeping/gateway_spec.rb` (the describe "the request's If-Match on updates") checks four things. The client's `"1"` is sent when the lookup read version 2. The lookup's version 2 is sent when no If-Match comes in. A 409 is raised with no resend. A legacy retry under the same idempotency key replays its receipt even though its If-Match no longer matches.
- `spec/requests/api/v1/timesheet_entries/gateway_spec.rb` checks that a forwarded If-Match of `"abc"` reaches the fake unchanged and answers 409 `version_conflict`. Another example ("more tests 37") counts two PATCHes in total, the second writer's and the stale one, so the stale write is sent once with no resend, and it keeps the second writer's note.
- `spec/requests/api/v1/timesheet_entries/update_parity_spec.rb` runs the stale If-Match case in the legacy, timekeeping and rollback owner states. Its separate legacy example pins the known limit: If-Match `"0"` after a second writer is saved and the row stays at version 0.
