---
module: timekeeping_demo
date: 2026-12-04
problem_type: convention
component: testing_framework
severity: medium
audience: both
related_components:
  - timekeeping
  - development_workflow
tags:
  - ruby-threads
  - timeout
  - fault-injection
  - test-cleanup
applies_when:
  - A Ruby fault check uses Timeout.timeout to bound a concurrent helper
  - A cleanup check compares Thread.list before and after an injected failure
---

# Identify owned writers in timeout-wrapped cleanup probes

## Context

A cleanup check can report a leaked writer even when every writer has stopped. The thread that survives can belong to the check's timeout mechanism instead.

The entry-write load helper, `load_run`, starts several writer threads. A fault check injected `IOError` into one writer while another remained blocked. It took a `Thread.list` baseline before calling the helper inside `Timeout.timeout`, then counted new threads after the error.

After writer cleanup was added, that check still counted one new thread. Identifying the survivor showed `Timeout stdlib thread`, not a load writer. This was observed with `timeout` 0.6.1; do not assume identical helper-thread behavior in other versions.

## Solution

To determine whether cleanup stopped the writers, retain the thread objects that the fault check creates or observes. Check those objects after the helper propagates the injected error.

For a blocked sibling, have the stand-in request publish its thread before waiting:

```ruby
siblings << Thread.current
release.pop
```

After catching the injected error, inspect that specific thread:

```ruby
sibling = siblings.pop
alive = sibling.alive?
puts "sibling_alive_after_load_run=#{alive}"
```

Keep a deadline around the check so broken cleanup cannot hang it. Release and join the observed sibling in the check's `ensure` block. Inspect writer liveness before that fallback cleanup, or the check would hide the defect it tests.

Use a whole-process thread difference only to find candidates for inspection. Identify each candidate before calling it a leaked writer.

## Why it matters

A nonzero thread difference measures newly observed threads, not ownership. Confusing the timeout helper with a writer can send correct cleanup code back for unnecessary changes.

The useful failure condition is narrower: a writer owned by the operation remains alive after the operation reports failure. Keeping its thread object makes that condition explicit without removing the timeout that protects the check itself.

## Evidence

- PR #715 adds an `ensure` block to `load_run` in `spec/integration/timekeeping/writes_beyond_web_threads_spec.rb`. It kills and joins the writer threads held in `threads`.
- The fault-check record for PR #715 reports `live writers after load_run failed: 1` after that cleanup change. Inspection identified the survivor as `Timeout stdlib thread` from `timeout` 0.6.1, rather than a writer.
- A separate fault check retained the blocked sibling's thread object. Its recorded output was `injected writer failure` followed by `sibling_alive_after_load_run=false`, with exit code 0.
