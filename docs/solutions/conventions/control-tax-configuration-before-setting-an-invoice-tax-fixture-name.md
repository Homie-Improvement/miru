---
module: InvoiceTax
date: 2026-12-04
problem_type: convention
component: testing_framework
severity: medium
audience: both
related_components:
  - pdf_generation
  - timekeeping
tags:
  - invoice-tax
  - factory-defaults
  - model-callbacks
  - persisted-fixtures
applies_when:
  - A test needs an invoice tax with a specific saved name
  - A test derives rendered or expected labels from saved invoice taxes
---

# Control the tax configuration before setting a fixture's name

## Context

Passing `name:` to `create(:invoice_tax, ...)` does not by itself establish the saved tax name. The factory also attaches a tax configuration. During validation, `InvoiceTax#snapshot_tax_configuration` copies that configuration's name when the association changes. This can replace the name supplied by the test.

The distinction matters when the name itself triggers the behavior under test. A short configuration name does not exercise wrapping, even when the factory call contains a long literal.

## Solution

For a test that needs an independent invoice tax, remove the configuration association and supply the calculation fields explicitly:

```ruby
tax_name = "New York State and Local Sales and Use Tax"
tax = create(:invoice_tax, invoice:, tax_configuration: nil,
  name: tax_name, calculation_method: :flat, value: 8.75, amount: 8.75)
expect(tax.reload.name).to eq(tax_name)
```

Check the saved name before rendering or building expected totals. This puts a failure at fixture setup instead of leaving the reader to diagnose a later comparison failure.

If the test needs configuration-backed behavior, give the configuration the required name instead. Do not remove the association from tests whose purpose depends on it.

## Why it matters

A test can derive both its rendered and expected labels from the same saved record. Their agreement alone does not prove that the intended long label survived validation. Checking the saved name establishes that the test reached the input condition it claims to cover.

This guidance concerns `InvoiceTax` fixtures with a tax configuration. It is not a general rule that factory associations override explicit attributes.

## Evidence

PR #705 changes `spec/services/timekeeping/financial_snapshot_spec.rb` to create the long-named tax with `tax_configuration: nil`, `calculation_method: :flat`, `value: 8.75`, and `amount: 8.75`.

Both added snapshot examples assert `expect(tax.reload.name).to eq(tax_name)` before rendering. One asserts an empty misprint list for the wrapped label. The other asserts exactly one tax-row misprint for an incorrect printed amount.
