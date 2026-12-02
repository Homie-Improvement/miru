---
module: invoices
date: 2026-12-02
problem_type: convention
component: testing_framework
severity: medium
audience: both
related_components:
  - service_layer
  - database
tags:
  - advisory-lock
  - lock-timeout
  - rspec
  - concurrency
  - hang-guard
applies_when:
  - A single-threaded spec holds a Postgres lock on a second connection and then calls code that must not wait for that lock
  - The holder releases the lock only after the call under test returns
---

# Set a local lock_timeout before a single-thread contended lock call

## Context

Some code must never wait for a lock that another transaction holds. `Invoices::OtherInvoiceClaimCheck#conflicts` is one example. It tries the per-entry advisory locks and returns nil when one is busy, because waiting deadlocks a save that checks several invoices' entries in one transaction.

The usual spec for this runs on one thread. It takes the lock on a second connection (`InvoiceOperationsRecord.with_connection` with `pg_advisory_lock`), calls the code, and frees the lock in `ensure`. If the code under test ever waits again, the call never returns. The `ensure` that frees the lock never runs, so the example hangs forever. Postgres sees two sessions, not a cycle, so it reports no deadlock. The regression shows up as a stuck CI job with no failure message.

## Solution

Before the contended call, set a short lock timeout on the connection that runs the code under test:

```ruby
ApplicationRecord.connection.execute("SET LOCAL lock_timeout = '2s'")

held = InvoiceOperationsRecord.with_connection do |other_connection|
  other_connection.select_value(lock_sql.call("pg_advisory_lock"))
  described_class.new.conflicts(request)
ensure
  other_connection.select_value(lock_sql.call("pg_advisory_unlock"))
end

expect(held).to be_nil
```

A try-lock (`pg_try_advisory_xact_lock`) does not wait, so the timeout does not affect it. A waiting lock (`pg_advisory_xact_lock`) raises a lock-timeout error after two seconds, and the example fails with that error instead of hanging. Use `SET LOCAL` so the setting ends with the test transaction. Reset it in `ensure` if later statements in the same example may need to wait.

Also assert `be_nil` on the value the call returns, not on a wrapper that can turn any answer into nil. Then check that the same call returns the conflict once the lock is free. That shows the nil came from the busy lock and not from an empty request.

## Why it matters

The point of these specs is to catch the waiting behaviour if it comes back. Without the timeout, they catch it only as a job that times out at the CI level, with no example named and no error. That makes the regression slow and hard to find. With the timeout, the failing example names itself and shows the lock-timeout error.

## Evidence

- PR #641 adds the example "with no keyword, returns nil rather than waiting or answering [] when only a later entry of the request is locked by another transaction" to `spec/services/invoices/other_invoice_claim_check_spec.rb`. It runs `SET LOCAL lock_timeout = '2s'` before it takes the lock on a second connection. Its comment says a waiting lock would block the single-threaded example forever, because the holder releases only after the call returns.
- The same PR changes `app/services/invoices/other_invoice_claim_check.rb` so `conflicts(request)` calls only `self.class.try_lock_entries`, which is the non-waiting path the timeout leaves unaffected.
