---
module: timekeeping
date: 2026-12-02
problem_type: convention
component: testing_framework
severity: medium
audience: both
related_components:
  - invoices
tags:
  - test-doubles
  - dependency-injection
  - method-signature
  - argument-error
  - claim-check
applies_when:
  - A spec injects a hand-written stand-in for a collaborator the class also builds by default
  - A change adds or edits a call to an injected collaborator
---

# Give an injected stand-in the exact arguments of the production method

## Context

`Timekeeping::ReservationClient` takes an injected `claim_check:`. In production it is `Invoices::OtherInvoiceClaimCheck`, whose `conflicts` takes only the request and never waits for a lock.

A draft of PR #642 made `admit` call `@claim_check.conflicts(request, wait: false)`. The spec's stand-in accepted the extra keyword, so the new admit spec passed. Against the real claim check the same call raised `ArgumentError` on every admit made with the default client. Review caught it, and the existing example "admit answers from the local claim check and sends no request to the service" failed with `ArgumentError` until the keyword was removed.

## Solution

Define the stand-in's method with exactly the production arguments, and say so in a comment. The fixed spec does this:

```ruby
# Takes only the request, like OtherInvoiceClaimCheck#conflicts, so a
# call with any other argument fails here as it would in production.
busy_claim_check.define_singleton_method(:conflicts) do |checked|
  asked << checked.entries
  nil
end
```

When a change edits a call to an injected collaborator, also run at least one spec that uses the default, uninjected object.

## Why it matters

A stand-in with a looser signature than the real method tests a contract that does not exist. Every spec that injects it stays green, and the failure appears only on the production path. A reviewer reading a one-argument change rarely reruns the default path.

## Evidence

- PR #642 adds the example "admit answers retryable claim_lock_busy without a service request when the injected claim check finds a claim lock busy" in `spec/services/timekeeping/reservation_client_spec.rb`, with the one-argument stand-in and the comment quoted above.
- In the same pull request, `app/services/timekeeping/reservation_client.rb` calls `@claim_check.conflicts(request)` with no keyword.
- Review of this pull request reported the `wait: false` mismatch. The author ran `SPEC_OPTS= bundle exec rspec spec/services/timekeeping/reservation_client_spec.rb --example 'admit answers from the local claim check and sends no request to the service'`: it failed with `ArgumentError` before the fix, and the whole file gave 74 examples, 0 failures after it.
