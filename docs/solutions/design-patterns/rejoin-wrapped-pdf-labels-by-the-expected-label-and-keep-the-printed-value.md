---
module: PdfGeneration::PrintedTotalsReader
date: 2026-12-04
problem_type: design_pattern
component: pdf_generation
severity: high
audience: both
related_components:
  - timekeeping
  - invoice_tax
tags:
  - pdf-text-extraction
  - wrapped-labels
  - misprint-check
  - fail-closed
applies_when:
  - Code maps lines of extracted PDF text onto expected rows
  - A printed label can be longer than the box it prints in
  - A comparison must still fail when a printed amount is wrong
---

# Rejoin wrapped PDF labels by the expected label, and keep the printed value

## Context

The money check compares an invoice's printed totals block with the expected rows from `InvoiceTotals#printed_rows`. `PrintedTotalsReader` reads the PDF text, and it used to give each text line to the next expected row. The totals box is narrow, and an `InvoiceTax` name can be up to 80 characters. So a valid name such as `New York State and Local Sales and Use Tax` wraps onto two or more lines. With line-by-line mapping, every later row shifts down one line and an extra `unexpected_0` row appears. A correctly printed invoice is then reported as a misprint.

Two fixes look easy and are both wrong. A looser comparison in `FinancialSnapshot.misprints` would hide real differences. Copying the expected label into the printed side would make the printed row match by construction. Either one lets a wrong total pass.

## Solution

Keep the fix in the reader, and let the expected row's label decide how far a printed row reaches:

- Take rows in print order. If the next line already equals the expected row, that row is complete. Never add later lines to it (`logical_row`).
- Otherwise, join the following lines one at a time. Keep joining only while the joined text is a strict start of the expected label, and only where that start ends at a line-break point: before a space, or right after a hyphen (`label_prefix?`, `absorb_label_lines`).
- Accept both places the amount can land, because the real layout has not been checked against a real browser print: on the label's first line (`"New York State and Local $8.75"` / `"Sales and Use Tax"`), or on its last line (`"New York State and Local"` / `"Sales and Use Tax $8.75"`).
- Join the pieces with a space. The one exception is a piece that ends in `-` where the expected text continues with no space (`"State-"` / `"and-Local"`). Then join them with no space (`join_pieces`).
- Build the row only from printed text. The amount comes from the printed line, so a wrong amount gives a row that differs from the expected row, in the right row, with no shift.
- When rows compete for a line, the current incomplete row wins. A line that continues its label joins it even if that line also equals a later expected row.
- In the value-on-last-line layout, `continues_label?` checks only the first word of the closing line and keeps the rest as the printed value. So a stray line whose first word carries the label on, such as `Sales Tax $1.00` after `New York State and Local`, is joined into that tax row. Only a line whose first word does not continue the label (for example `Late fee $25.00`, or another tax's row after a complete one) becomes the next row or an `unexpected_<n>` row.

## Why it matters

The rule fixes false failures without opening a way for a wrong value to pass. The printed value is never replaced by the expected one. A stray line that does get joined, because its first word continues the label, still makes the row differ from the expected row, so the misprint check fails on that row. It is just not reported as a separate `unexpected_<n>` row. Checking only at line-break points keeps the reader from accepting half a word. The same rule covers three-line wraps, so it works for every name length the model allows, not only for two-line wraps.

One break is not handled: a break inside a word with no hyphen. That kind of break needs a CSS wrap rule, and the template sets none. If someone adds one, this reader must change.

## Evidence

- PR #705 replaces the line-by-line `middle_rows` in `app/services/pdf_generation/printed_totals_reader.rb` with a reduce over the expected middle rows. The new private helpers are `logical_row`, `wrapped_row`, `value_on_last_line_row`, `value_on_first_line_row`, `absorb_label_lines`, `continues_label?`, `join_pieces` and `label_prefix?`. In that file, `continues_label?` builds its candidate from `line.split(" ").first` only.
- `spec/services/pdf_generation/printed_totals_reader_spec.rb` adds examples for these cases: the amount on the first line and on the last line, a break after a hyphen, a three-line wrap in both layouts, and a wrong amount that stays in `tax_0`. It also covers a stray `Late fee $25.00` line kept as `unexpected_0`, and a whole `Sales Tax $1.00` row that is not joined onto a complete row. Two more examples cover the competing-row case: a second tax `Sales and Use Tax $8.75` that equals the first label's continuation, and taxes whose names share a start (`Sales Tax`, `Sales Tax Local`).
- `spec/services/timekeeping/financial_snapshot_spec.rb` adds two end-to-end examples. With the wrapped label and the right amount, `FinancialSnapshot.misprints` returns `[]`. With a wrong amount, it returns exactly one misprint, for `:tax_0`.
- The review finding for this change records the reader spec run (20 examples, 0 failures) and the snapshot spec run (35 examples, 0 failures).
- Pointer, not shown by this change: the change's plan names an earlier note, `docs/solutions/design-patterns/check-printed-output-against-independent-expected-values-inside-one-snapshot.md`, as the fail-closed rule it keeps.
