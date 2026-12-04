---
module: timekeeping
date: 2026-12-04
problem_type: convention
component: testing_framework
severity: medium
audience: both
related_components:
  - pdf_generation
tags:
  - negative-control
  - money-guard
  - dependency-injection
  - invoice-pdf
applies_when:
  - "A check takes an injectable renderer or reader, such as FinancialSnapshot.take render:"
  - Writing a control that proves the check fails on a wrong document
---

# Run renderer negative controls through the default renderer, not an injected one

## Context

`Timekeeping::FinancialSnapshot.take` accepts `render:`, a callable that turns an invoice into PDF text. Unit specs pass a lambda through it so they need no browser. The first wrong-total controls in the money guard also passed their own `render:`.

A control like that replaces the very code under suspicion. The original bug was a default path that returned computed totals instead of reading the PDF. A control with an injected renderer passes even if that bug comes back.

## Solution

Break the input the default renderer reads, then call the check with no seam override:

- `money_guard_alter_invoice_html` wraps `PdfGeneration::InvoiceService.new` and changes its `html_content` with Nokogiri.
- The control then calls `FinancialSnapshot.take(company_id:)` without `render:`, so the snapshot prints through `PRINT_INVOICE` and Chrome.
- It asserts the exact `Misprint`: the invoice, the printed sub-total and the expected total.

Keep injected renderers for fast unit specs of the comparison logic. Do not count them as proof that production reads the real document.

Shared stubs need the same care. `spec/support/pdf_generation_stub.rb` fakes the browser for the default suite, so it skips examples tagged `:integrated_runtime`. Without that skip, the stub would also replace `InvoiceTextPrinter.open` with a printer that returns each invoice's expected totals lines, so the live controls would never print the altered HTML and the default path would go unchecked.

## Why it matters

A control proves only the path it runs. If it swaps out the component that caused the bug, it stays green when that component regresses. Before you trust a control, ask which production code it bypasses.

## Evidence

- PR #691, `spec/integration/timekeeping/money_guard_spec.rb`: the two template controls use `money_guard_alter_invoice_html` and call `Timekeeping::FinancialSnapshot.take(company_id: fork_and_leaf.id)` with no `render:`. The comment says each control "goes through the same printing path as the snapshots above".
- `spec/support/pdf_generation_stub.rb` adds `next if example.metadata[:integrated_runtime]` so live examples keep the real browser, and for other examples it stubs `PdfGeneration::InvoiceTextPrinter.open` to print `InvoiceTotals#printed_rows`.
- A code review on this pull request asked for this change: controls that pass `render:` would not catch the default renderer returning computed totals. The author moved both controls to the default path.
