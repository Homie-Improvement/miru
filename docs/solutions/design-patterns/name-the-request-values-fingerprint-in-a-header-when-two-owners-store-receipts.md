---
module: timekeeping
date: 2026-12-03
problem_type: design_pattern
component: service_layer
severity: high
audience: both
related_components:
  - api_layer
  - timekeeping_rules
tags:
  - idempotency
  - fingerprint
  - handoff
  - cross-owner-replay
applies_when:
  - Two stores can each write an idempotency receipt and a handoff copies receipts between them
  - A retry may reach the owner that did not store the receipt
---

# Name the request-values fingerprint in a header when two owners store receipts

## Context

An idempotency receipt is the stored answer to a write. It is found by company, actor, operation and key. Its fingerprint then decides whether the retry is the same request (replay) or a reused key (422 `idempotency_key_reused`).

Time entries have two owners. `Timekeeping::LocalOwner` in the monolith hashed the request values the gateway passed. Timekeeping's `EntryCommand.build` hashed the wire body. The body adds values read from state, such as the project's billing default or the entry's stored source fields, and a bulk body lists only the ids that were sent. The handoff copies receipt rows unchanged. So a receipt one owner stored, carried to the other, refused a same-values retry.

## Solution

- Put the fingerprint rule in one shared function both apps call: `TimekeepingRules::RequestFingerprint.digest(values)`, which is `Digest::SHA256.hexdigest(JSON.generate(values))`. Key order is kept, never sorted, because stored receipts already hold digests of those exact bytes.
- Hash the request values, not the built body. A body changes when state changes between attempts. The request values do not.
- The receiver cannot work out the request values from the body. So the caller sends the digest in an optional `Idempotency-Fingerprint` header, and the receiver stores it as the receipt fingerprint.
- Refuse a malformed header value with 400 (`FORMAT = /\A[0-9a-f]{64}\z/`). A bad value stored as a fingerprint could never match a later retry.
- With no header, keep the body digest. On compare, accept either the named fingerprint or the body digest (`EntryCommand#matches_fingerprint?`), so receipts stored before the header existed keep answering.
- Run every fingerprint compare only after the company, actor, operation and key lookup. Then a false header can at worst replay the caller's own answer.

## Why it matters

Without one agreed input, every handoff turns valid retries into 422s. The client then cannot tell whether its write landed. Picking the built body as the shared input instead would reopen the older bug, where a retry was refused after a billing default changed. The header is extra complexity. It is needed because only the caller holds the request values.

## Evidence

- PR #656 adds `gems/timekeeping_rules/lib/timekeeping_rules/request_fingerprint.rb`, with `digest`, `HEADER` and `FORMAT`. `app/services/timekeeping/local_owner.rb` and `app/services/timekeeping/legacy_create_replay.rb` now call it.
- `app/services/timekeeping/entry_write_client.rb` sends the header through `optional_headers`. `app/services/timekeeping/gateway.rb#request_fingerprint` computes it from the same `as_json_value(identity)` the prepared path uses.
- `timekeeping/app/services/timekeeping/entry_command.rb` adds `parse_named_fingerprint`, `body_fingerprint` and `matches_fingerprint?`. `timekeeping/app/services/timekeeping/entry_writer.rb#answer_from` uses `matches_fingerprint?`.
- `gems/timekeeping_rules/spec/timekeeping_rules/request_fingerprint_spec.rb` pins the digest to the exact serialized string and shows that reversed key order gives another digest.
- `contracts/timekeeping/entry_api.yml` adds the `named_fingerprint` rule. `docs/architecture/timekeeping-soa.md` section 5.1 now says "different request values" where it said "different body".
