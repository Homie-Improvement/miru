---
module: invoices
date: 2026-12-02
problem_type: convention
component: testing_framework
severity: medium
audience: both
related_components:
  - database
tags:
  - rspec
  - activerecord-rollback
  - vacuous-assertion
  - transaction
applies_when:
  - A spec captures the value of an ApplicationRecord.transaction block and asserts on it
  - The block raises ActiveRecord::Rollback to undo its writes
---

# Do not assert on a transaction result when the block raises Rollback

## Context

A spec sometimes wraps the call under test in `ApplicationRecord.transaction` and raises `ActiveRecord::Rollback` at the end, to undo what the call wrote. When the block raises `ActiveRecord::Rollback`, the transaction swallows the error and returns nil. It does not return the value the code under test produced.

So `held = ApplicationRecord.transaction { result = code_under_test; raise ActiveRecord::Rollback }` followed by `expect(held).to be_nil` always passes. It passes if the code returns nil, an empty list, or a full list of conflicts.

## Solution

Assert on the value the code returns, not on the value of a block that may raise `ActiveRecord::Rollback`. Either call the code outside any rollback block, or save its answer in a local variable inside the block and assert on that variable after the block ends. In `spec/services/invoices/other_invoice_claim_check_spec.rb`, the busy-lock examples assign `described_class.new.conflicts(request)` as the last value of the `with_connection` block and assert `be_nil` on it directly.

When nil is the signal a caller depends on, also check the other side. Free the lock and assert that the same call returns the conflict. A vacuous nil check cannot pass that second assertion.

## Why it matters

For the claim check, nil means "the claims were not read", and the caller turns it into a retryable `claim_lock_busy` answer. An empty list means "no entry is claimed". A check that cannot tell nil from an empty list cannot catch the bug where a busy lock lets a draft settle unchecked.

## Evidence

- PR #641 changes `spec/services/invoices/other_invoice_claim_check_spec.rb`. Its busy-lock examples assert `expect(held).to be_nil` on the value `conflicts(request)` returns from a `with_connection` block, with no `ActiveRecord::Rollback`, and then assert the `on_another_invoice` conflict once the lock is free.
- An earlier example in this pull request raised `ActiveRecord::Rollback` around the busy-lock call and was removed. That example is not in the final diff, so this point rests on review discussion, not on code a reader can see. Verification step: in a console, run `ApplicationRecord.transaction { 1; raise ActiveRecord::Rollback }` and confirm it returns nil.
