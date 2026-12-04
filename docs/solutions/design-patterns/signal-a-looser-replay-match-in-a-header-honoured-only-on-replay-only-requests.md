---
module: timekeeping
date: 2026-12-04
problem_type: design_pattern
component: timekeeping_provider
severity: medium
audience: both
related_components:
  - timekeeping_gateway
  - timekeeping_rules
  - fake_timekeeping
tags:
  - idempotency
  - replay-only
  - request-header
  - rollout
  - allowlist
applies_when:
  - A provider must learn a new way to match a retry to an older receipt
  - Gateway and provider can deploy in either order
---

# Signal a looser replay match in a header honoured only on replay-only requests

## Context

Timekeeping had to match a retry to an older body-digest receipt after some body fields changed. Two simpler signals were rejected:

- Leave the changed field out of the replay body. An older provider digests the body as sent, so receipts that match today would start to miss while the gateway ships first.
- Have the provider always swap the source fields from the stored answer. Then a retry that changed an explicit `source_metadata` would still replay, so a supplied value goes unchecked.

## Solution

Keep the body byte-identical and add a header, `Idempotency-Answer-Fields`, listing the fields to take from the stored answer.

- The header name and its allowlist live once, in `TimekeepingRules::AnswerFields` (`FIELDS = %w[source source_metadata]`). The provider, the in-memory fake and the gateway client all use it.
- The provider reads the header only on a replay-only PATCH (`route == :update` and `Idempotency-Replay: only`). A replay-only PATCH never writes. Every other request, an ordinary PATCH included, ignores the header, so it cannot loosen the match of a write that may commit.
- On a replay-only PATCH, a value naming any other field (for example `note`) answers 400. Naming `note` would let a retry with a changed note replay before the edit policy runs.
- The new match is a separate predicate, `EntryCommand#matches_answer?`, OR-ed into `EntryWriter#answer_from`. `matches_fingerprint?` is unchanged, so nothing that matches today stops matching.
- A stored answer that is not a JSON object, or lacks a named field, gives no match. The request gets the ordinary 422, not a 500.

## Why it matters

An older provider ignores an unknown header, so either deploy order is safe. Limiting the header to requests that never write keeps the looser match away from anything that commits. The allowlist stops a caller from using the header to skip the check on a value it supplied. When you add a new matching rule for retries, prefer an additive header plus an allowlist over a change to the body that existing receipts were digested from.

## Evidence

- PR #696, `gems/timekeeping_rules/lib/timekeeping_rules/answer_fields.rb`: `HEADER`, `FIELDS`, `parse` returning nil for any other name, and `rebuilt_body` using `Hash#merge` so replaced keys keep their position.
- `timekeeping/app/services/timekeeping/entry_command.rb` in PR #696: `parse_answer_fields` returns `[]` unless the route is `:update` and replay-only, and raises `ActionController::BadRequest` for other names; `matches_answer?` parses the stored body safely.
- `timekeeping/app/services/timekeeping/entry_writer.rb` in PR #696 ORs `matches_answer?` into `answer_from`.
- `timekeeping/spec/requests/v1/entry_writes_spec.rb` in PR #696 covers: the header ignored on an ordinary PATCH (422), 400 for `"note"` and `"source,note"`, and 422 when the stored answer is a JSON array.
- `contracts/timekeeping/entry_api.yml` in PR #696 adds `headers.idempotency_answer_fields`. A build review found its first wording implied an ordinary PATCH could answer 400; it was reworded to say every other request, an ordinary PATCH included, ignores the header.
