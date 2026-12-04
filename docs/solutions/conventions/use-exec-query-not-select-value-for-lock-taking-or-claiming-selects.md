---
module: timekeeping
date: 2026-12-04
problem_type: convention
component: database
severity: medium
audience: both
related_components:
  - service_layer
tags:
  - query-cache
  - advisory-lock
  - activerecord
applies_when:
  - A SELECT has side effects, such as taking an advisory lock or claiming a row
  - The same SELECT text can run twice in one request or job
---

# Use exec_query, not select_value, for SELECTs that take locks or claim rows

## Context

Rails turns the query cache on for each request and job run. Inside it, `select_value`, `select_values` and `select_all` return the cached result for SQL text already run in the block. That is fine for reads. It is wrong for a SELECT whose point is its side effect, such as `TAKE_SQL` in `Timekeeping::PendingCreateKeys`, which calls `pg_try_advisory_xact_lock_shared` and returns the slot's kept key. A second identical take in one cached block would get the first answer back without running, so it neither takes the lock nor sees the key the slot holds now.

## Solution

Run such statements through `connection.exec_query(...)`, which skips the query cache, and read the value from `.rows`. `PendingCreateKeys.select_key` does this for the take, insert and unlock statements. Add a spec that runs the claim twice inside `ApplicationRecord.cache` and expects the current answer.

## Why it matters

The bug does not show in a console or a plain spec, where the cache is off. It shows only in requests and runners, where the wrong cached key or a skipped lock leads to a duplicate entry or a wrong answer.

## Evidence

- PR #704, `app/services/timekeeping/pending_create_keys.rb`: `select_key` uses `exec_query` with a comment naming the query cache as the reason.
- `spec/services/timekeeping/pending_create_keys_spec.rb` example "takes the kept key with the query cache on" runs two failed tries inside `ApplicationRecord.cache` and expects the same kept key.
