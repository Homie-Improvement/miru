---
module: timekeeping
date: 2026-12-04
problem_type: convention
component: testing_framework
severity: medium
audience: both
related_components:
  - timekeeping_demo
  - development_workflow
tags:
  - load-test
  - concurrency
  - ruby-threads
  - live-spec
  - render-yaml
applies_when:
  - A spec claims N concurrent writers against a live runtime
  - A load result only means something at a specific process and thread count
---

# Release load writers through a barrier and assert the peak in flight

## Context

The live check in `spec/integration/timekeeping/writes_beyond_web_threads_spec.rb` must show that 20 and 32 writers in flight at once all get 2xx answers at the shipped 2 x 5 web capacity. The first version started each writer thread as soon as it was created and counted only the answers. Review found that this showed the totals were right, but not that the writers overlapped. A check like that can pass even when the bug it guards is still present.

## Solution

Make the check prove its own preconditions before it reads results.

1. **Start barrier.** Each writer pushes to a `ready` queue and then blocks on `start.pop`. The main thread waits for every `ready`, then releases all writers together.
2. **Measure overlap.** A mutex-guarded counter tracks requests in flight and keeps the peak. Assert `peak_in_flight == writers` before you assert anything about the answers.
3. **Pin capacity to the shipped source.** Read `WEB_CONCURRENCY` and `RAILS_MAX_THREADS` from the `miru-shared` group in `render.yaml`. Compare them with `ENV`, and fail when they differ. Do not skip. The CI step sets the same two values on its own `env`.
4. **Count raw rows.** Count stored entries with a plain `COUNT(*)` and no `DISTINCT`, filtered by a note prefix unique to each level and run. Read the count only after three readings a second apart agree. Then assert two things: 2xx answers equal creates sent, and stored rows equal 2xx answers.
5. **No hidden retries.** Set `http.max_retries = 0`. Use a read timeout far above the server's 5 s forward timeout, so a server-side failure shows as its `503` and not as this client's own timeout.

## Why it matters

Each step closes a way the check could pass without proving the claim:

- Without the barrier, early writers can finish before late ones start, so the load never reaches the thread count.
- Without the capacity pin, a runtime on default settings (one process, 3 threads) tests a different threshold.
- A skip would look like a pass, so a capacity mismatch must fail.
- Without the raw count, writes that committed while their client got `503`, or duplicate writes, stay hidden.
- Without `max_retries = 0`, Net::HTTP could resend a request on its own, so the check would no longer count each create exactly once.

## Evidence

- PR #715 adds `spec/integration/timekeeping/writes_beyond_web_threads_spec.rb`. Its `load_run` uses `ready`/`start` queues, tracks `peak_in_flight` under a `Mutex`, and the example asserts `expect(peak_in_flight).to eq(writers)`.
- The same spec reads `render.yaml` in `load_shipped_settings` and compares it with `ENV` at the top of the example. `load_stored_count` runs `SELECT COUNT(*) FROM entries WHERE company_id = $1 AND starts_with(note, $2)`, and `load_settled_count` waits for three equal readings.
- `.github/workflows/validations.yml` in PR #715 runs this spec with `WEB_CONCURRENCY: "2"` and `RAILS_MAX_THREADS: "5"` on the step.
- During review of PR #715, a local run with a 50 ms stand-in create reported `writers=20 answers=40 peak=20; writers=32 answers=64 peak=32` once the barrier was in place.
