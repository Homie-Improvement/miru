# frozen_string_literal: true

module Timekeeping
  # Compares the totals an invoice PDF prints with the totals it should print.
  #
  # A before/after snapshot cannot see a template that prints a wrong total,
  # because the template prints the same wrong value both times. This check
  # compares each print with an expected value computed apart from the
  # template, so such a template fails on its first print.
  module PrintedTotalsCheck
    # One printed total that differs from what the invoice should print. A
    # printed value of nil means the PDF did not show that total.
    Mismatch = Data.define(:invoice_id, :field, :printed, :expected)

    # A missing sub-total or grand total is always wrong. A discount is printed
    # only when the invoice has one, so an absent discount is right when none
    # is expected.
    REQUIRED_FIELDS = %i[sub_total total].freeze
    OPTIONAL_FIELDS = %i[discount].freeze

    module_function

    # printed and expected: { sub_total:, total:, discount:, taxes: [[label, value], ...] },
    # as PdfGeneration::PrintedInvoiceText.read and InvoiceTotals#expected_print return them.
    def mismatches(invoice_id:, printed:, expected:)
      field_mismatches = (REQUIRED_FIELDS + OPTIONAL_FIELDS).filter_map do |field|
        printed_value = printed.fetch(field)
        expected_value = expected.fetch(field)
        missing = REQUIRED_FIELDS.include?(field) && printed_value.nil?
        next unless missing || normalize(printed_value) != normalize(expected_value)

        Mismatch.new(invoice_id:, field:, printed: printed_value, expected: expected_value)
      end

      field_mismatches + tax_mismatches(invoice_id, printed.fetch(:taxes), expected.fetch(:taxes))
    end

    # Tax rows are compared as sorted lists, so the order the template prints
    # them in does not matter, while a changed, missing or extra row does.
    def tax_mismatches(invoice_id, printed_taxes, expected_taxes)
      printed_rows = sorted_rows(printed_taxes)
      expected_rows = sorted_rows(expected_taxes)
      return [] if printed_rows.all?(&:last) && printed_rows == expected_rows

      [Mismatch.new(invoice_id:, field: :taxes, printed: printed_taxes, expected: expected_taxes)]
    end

    def sorted_rows(rows)
      rows.map { |label, value| [normalize(label), normalize(value)] }.sort_by { |label, value| [label.to_s, value.to_s] }
    end

    def normalize(value)
      value&.squish
    end
  end
end
