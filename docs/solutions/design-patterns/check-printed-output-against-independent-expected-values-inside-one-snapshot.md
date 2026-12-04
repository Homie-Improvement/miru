---
module: timekeeping
date: 2026-12-04
problem_type: design_pattern
component: service_layer
severity: high
audience: both
related_components:
  - pdf_generation
  - timekeeping_handoff
tags:
  - money-check
  - financial-snapshot
  - invoice-pdf
  - template-defect
applies_when:
  - A check compares snapshots taken before and after an operation by the same code
  - The value under check is something a client sees, such as a printed invoice total
---

# Check printed output against independent expected values inside one snapshot

## Context

`Timekeeping::FinancialSnapshot` is the money check for a cutover, rollback and re-cutover. It took a snapshot before and after, then compared them. Its printed totals came from `PdfGeneration::InvoiceService.printed_totals`, which computes totals without rendering the template.

That check was blind to template defects. The snapshot never rendered the template. If `app/views/pdfs/invoices.html.erb` printed the sub-total as the grand total, both snapshots still held the correct computed values. The compare passed because it never saw the template's output at all. Only stored-value changes failed it.

Reading the real PDF fixes that, but it is not enough on its own. A before/after compare of the same code also cancels out any defect present on both sides. So the new check must work inside one snapshot.

## Solution

Add a second check that works inside one snapshot, beside the before/after compare:

- The printed side comes from the real document. `FinancialSnapshot.take` prints each invoice through the same Chrome path clients receive, and `PdfGeneration::PdfText.extract` reads the PDF text. `PdfGeneration::PrintedTotalsReader.read` picks out the totals lines.
- The expected side is built from the invoice alone, without printing: `InvoiceTotals#printed_rows`.
- The snapshot stores both as `[:printed_row, invoice_id, row]` and `[:expected_row, invoice_id, row]`. `FinancialSnapshot.misprints(snapshot)` returns each row where they differ.
- Read the PDF, not the HTML. Print CSS can hide the correct total and show a wrong one. Chrome applies that CSS before printing, so only the PDF shows what the client sees.
- Fail closed. A missing line reads as `nil` and counts as a misprint. Two "Total Due" lines anywhere in the document give a `nil` total. An extra line is kept as `unexpected_<n>`. The one exception is a line that continues a wrapped label: it is joined into that row, and the row keeps its printed value (see `rejoin-wrapped-pdf-labels-by-the-expected-label-and-keep-the-printed-value.md`). A snapshot with no printed rows at all (an old-format file) still fails, because `:total` is always required. A print failure raises `PrintFailed` naming the invoice; it never skips it.
- Let the expected rows decide which optional rows exist. A zero discount has no expected row, so its absence is not a misprint.

## Why it matters

A before/after compare only proves the operation changed nothing. It cannot prove the output was right to begin with. Any defect in the code that produces both sides cancels out. To catch that kind of defect, compare the output against a value that a different path computes. Do that at every snapshot, not only against the baseline.

## Evidence

- PR #691 rewrites the class comment in `app/services/timekeeping/financial_snapshot.rb` to say a before/after compare cannot see a template defect, and adds `misprints`, `REQUIRED_ROW = :total` and `PrintFailed`. The removed comment says the printed totals were read without rendering the PDF.
- `app/services/pdf_generation/printed_totals_reader.rb` counts every total-due line in the document and reads a total only when exactly one follows the sub-total.
- `lib/timekeeping/handoff/reconciliation.rb` adds `misprinted_rows`, whose comment says the compare cannot see a template defect.
- `spec/services/timekeeping/financial_snapshot_spec.rb` ("more tests 10") shows two snapshots with the same wrong total: `compare` returns `[]` while `misprints` reports the `:total` row on both.
- `spec/integration/timekeeping/money_guard_spec.rb` adds a control that hides the correct total with `@media print` CSS and shows the sub-total in a sibling span.
