---
module: timekeeping
date: 2026-12-04
problem_type: design_pattern
component: service_layer
severity: high
audience: both
related_components:
  - api_layer
  - mcp
tags:
  - idempotency
  - keyless-create
  - resend
  - duplicate-entries
applies_when:
  - The server picks an idempotency key for a request whose client sent none
  - A stored receipt could answer a request the server cannot prove is a re-send
---

# Answer a keyless create replayed from a held key with 409, not success

## Context

A create can time out at the monolith and still commit in Timekeeping. Clients that send no `Idempotency-Key` (the CLI, the MCP proxy without a tool key, plain API callers) then re-send it under a new request id. To stop a second entry, `Timekeeping::PendingCreateKeys` holds a random key per slot. A slot is a SHA-256 digest of company, actor kind, actor, agent, full path and raw body (`WriteContext.pending_create_slot`). A re-send after a failed answer takes the held key, so Timekeeping replays its stored receipt.

The trap: a second, deliberate save with the same values builds the same slot. Without a client key the server cannot tell it from a re-send. If the replayed receipt is answered as `200`, the user is told the second save was recorded when nothing was stored for it.

## Solution

- Track whether this create wrote a new entry or was answered from a receipt. The gateway sets `@wrote_entry = true` only when it writes (`created_entry` when not replayed, and `save_legacy_entry`), and exposes `wrote_entry?`.
- In `create_under_pending_key`, when the keyed create did not write, raise `Timekeeping::Gateway::EarlierSaveStored` with the stored entry id.
- Render it as `409` with `reason: matches_earlier_save` and `stored_entry_id` (`render_earlier_save_stored` in `ErrorHandler`).
- Release the held key on that path, so sending the same create once more stores a new entry.
- Callers that want a re-send answered with the first success must send their own `Idempotency-Key`. Keyed requests keep the normal replay-as-success behaviour.
- Keep the server-held key to creates only. Keyless updates and deletes stay keyed by request id, so an edit back to earlier values (30, 60, 30) is applied, not replayed.

## Why it matters

An idempotent replay is only safe when the key proves the request is the same operation. A key the server chose from the request values proves only that the values match. Answering success there trades a visible duplicate for an invisible lost save, which is worse for recorded time and billing. The 409 keeps the dedup (one entry per re-send) and tells the caller exactly which entry exists, so it can decide.

One gap stays: the monolith deduplicates only failures it saw itself. If a caller's own read timeout fires before the monolith finishes a create that succeeds, the key is released and the re-send stores a second entry. Such callers should send a key.

## Evidence

- PR #704 adds `EarlierSaveStored` and `MATCHES_EARLIER_SAVE_REASON` in `app/services/timekeeping/gateway.rb`, raised from `create_under_pending_key` when `keyed.wrote_entry?` is false.
- `app/controllers/concerns/error_handler.rb` renders it as status 409 with `stored_entry_id`; `config/locales/en.yml` adds the `matches_earlier_save` message.
- `spec/requests/api/v1/timesheet_entries/gateway_spec.rb` example "never reports an identical keyless web save after a failed one as saved without storing it" expects 409 on the second send, 200 on the third, and two stored entries.
- `spec/requests/api/v1/cli/timesheet_entries/idempotent_replay_spec.rb` pins that keyless CLI updates 30, 60, 30 leave the entry at 30.
- `docs/architecture/timekeeping-soa.md` section 10.1 states the rule and the caller-timeout gap.
