---
module: timekeeping-money-guard
date: 2026-12-04
problem_type: design_pattern
component: service_layer
severity: high
audience: both
related_components:
  - app/services/timekeeping/printed_totals_check.rb
  - app/services/pdf_generation/pdf_text.rb
  - app/services/pdf_generation/invoice_totals.rb
  - spec/integration/timekeeping/money_guard_spec.rb
tags:
  - money-guard
  - invoice-pdf
  - financial-snapshot
  - template-defect
  - pdf-reader
applies_when:
  - Guarding money values that clients see in a rendered document
  - A before/after snapshot is the only check on rendered output
---

# Check the delivered PDF against an independent expected value, not only a before/after snapshot

## Context

The money guard compared a financial snapshot taken before and after each handoff. Its "printed" totals came from code that renders nothing. A template that printed the sub-total as the grand total passed: the snapshot never saw the template, and even if it had, the same wrong value would print before and after, so the diff stays empty.

## Solution

Two things are needed, and either alone is blind:

1. **Read what the client receives.** `Timekeeping::PrintedTotalsCheck.verify!` prints each invoice through `PdfGeneration::InvoiceService` with Chrome and reads the PDF text through `PdfGeneration::PdfText.extract` (the only caller of the `pdf-reader` gem). Reading the template's HTML is not enough: text hidden with `display:none` is in the HTML but not in the PDF, so a hidden correct total beside a visible wrong one would pass an HTML reader.
2. **Compare with a value computed apart from the template.** `PdfGeneration::InvoiceTotals#expected_print` gives the totals the PDF should show; `mismatches` compares field by field and `Mismatched` names the invoice, field, printed and expected values.

Keep the before/after snapshot too: it still catches a stored amount that changed during a transfer. The two checks answer different questions.

Know the limit: `expected_print` builds on `InvoiceTotals#printed`. If the template's own values come from the same class, an arithmetic error there reaches both sides and is not caught. This check proves the PDF prints what it was given, not that the arithmetic is right.

Reading totals from PDF text has traps of its own, which `PdfGeneration::PrintedInvoiceText` handles: find each value by its printed label, never by position; read only from the last sub-total row (line items are user text); match the longest label ("VAT reduced" before "VAT"); squish labels, because HTML prints "City  Tax" as "City Tax". Raise on unreadable bytes instead of returning empty text, so an unread total never looks absent.

## Why it matters

A green before/after compare reads as "money is safe", yet it cannot see any defect that is deterministic in the code under test. Clients receive the PDF, so a wrong printed total is a real billing error that only a check on the PDF itself, against an outside expected value, will catch.

## Evidence

- PR #678, `app/services/timekeeping/printed_totals_check.rb`: the module comment states that a before/after snapshot cannot see a template that prints a wrong total because it prints the same wrong value both times.
- PR #678, `spec/services/timekeeping/financial_snapshot_spec.rb`: with the grand-total span swapped to `sub_total`, `FinancialSnapshot.compare` of baseline and a new `take` is `[]` while `PrintedTotalsCheck.verify!` raises `Mismatched` with a `:total` field.
- PR #678, `spec/services/pdf_generation/pdf_text_spec.rb`: a PDF printed from HTML holding a `display:none` `$999.00` beside `$560.00` yields text with `$560.00` and without `$999.00`.
- PR #678, `spec/services/timekeeping/printed_totals_check_spec.rb`: the example that hides the right grand total with CSS and shows the sub-total expects `Mismatched`.
- PR #678, `app/services/pdf_generation/invoice_totals.rb`: `expected_print` starts from `printed`.
- PR #678, `spec/services/pdf_generation/printed_invoice_text_spec.rb`: examples cover label-not-position reading, line items that start with a total's label, "VAT" against "VAT reduced", and "City  Tax".
