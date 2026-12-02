---
module: spec/meta
date: 2026-12-02
problem_type: convention
component: testing_framework
severity: low
audience: both
related_components:
  - rspec
tags:
  - meta-spec
  - source-scan
  - expect-owner-state
  - unnamed-examples
applies_when:
  - A meta spec reads spec files as text to check that every example calls a helper
---

# Match unnamed examples in per-example source scans

## Context

The regression rule here is that every example calls `expect_owner_state!` right before the action it proves. A meta spec checks this by reading the listed spec files as text. It finds where each example starts and looks for the call in the example's body. The first pattern matched only named examples, such as `it "..."`. But the model specs hold many one-line matcher examples like `it { is_expected.to validate_presence_of(:name) }`, plus an `it do` block. The scan never inspected those examples, so it passed while they lacked the call.

## Solution

Match every example form. The pattern in PR #631 is:

```ruby
example_start = /^\s*it(\s*[("'{]|\s+do\b)/
```

This matches `it { ... }`, `it do`, `it "named" do` and `it("x")`. It does not match `items.each do` or `it_behaves_like`. To satisfy the rule, turn each one-liner into a block that makes the call before the matcher:

```ruby
it do
  expect_owner_state!
  is_expected.to validate_presence_of(:name)
end
```

The generated example titles stay the same.

## Why it matters

A scan that skips an example form gives no failure that shows the gap. It reports success over the examples it found. The files most likely to hold one-liners are model specs with shoulda matchers, which are exactly the files listed for this rule.

## Evidence

In PR #631, `spec/meta/timekeeping_invoice_report_regression_specs_spec.rb` defines the `example_start` pattern above. Its comment says it covers named and unnamed examples. The same PR rewrites each `it { is_expected... }` example in `spec/models/invoice_spec.rb` and `spec/models/invoice_line_item_spec.rb` as an `it do` block that calls `expect_owner_state!` first. Code review on this pull request found that the earlier pattern skipped these forms. The author's check of the new pattern matched `it { is_expected.to x }`, `it do`, `it "named" do` and `it("x")`, and rejected `items.each do` and `it_behaves_like`.
