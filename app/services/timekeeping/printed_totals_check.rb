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

    # Raised by verify! when any invoice prints a total it should not. The
    # message names every invoice, field, printed value and expected value.
    class Mismatched < StandardError
      attr_reader :mismatches

      def initialize(mismatches)
        @mismatches = mismatches
        super(describe(mismatches))
      end

      private

        def describe(mismatches)
          lines = mismatches.map do |mismatch|
            "invoice #{mismatch.invoice_id} #{mismatch.field}: " \
              "printed #{mismatch.printed.inspect}, expected #{mismatch.expected.inspect}"
          end
          "Invoice PDFs print totals that differ from the invoice totals:\n#{lines.join("\n")}"
        end
    end

    # A missing sub-total or grand total is always wrong. A discount is printed
    # only when the invoice has one, so an absent discount is right when none
    # is expected.
    REQUIRED_FIELDS = %i[sub_total total].freeze
    OPTIONAL_FIELDS = %i[discount].freeze

    module_function

    # Prints every invoice of the company to PDF, discarded ones included as
    # in FinancialSnapshot, and raises Mismatched naming each wrong total. A
    # caller that checks many companies passes one browser for all of them,
    # so a handoff pays one Chrome start; without one, a browser is opened for
    # this company alone, and none for a company with no invoices. Printing
    # errors are not rescued: an invoice that cannot be printed is a failed
    # check, never a skipped one.
    def verify!(company_id:, browser: nil)
      invoices = Company.find(company_id).invoices.order(:id).to_a
      return if invoices.empty?

      found =
        if browser
          invoices.flat_map { |invoice| invoice_mismatches(invoice, browser) }
        else
          PdfGeneration::BaseService.with_browser do |own_browser|
            invoices.flat_map { |invoice| invoice_mismatches(invoice, own_browser) }
          end
        end
      raise Mismatched, found if found.any?

      nil
    end

    def invoice_mismatches(invoice, browser)
      expected = PdfGeneration::InvoiceTotals.new(invoice).expected_print
      pdf = PdfGeneration::InvoiceService.new(invoice).process(browser:)
      printed = PdfGeneration::PrintedInvoiceText.read(
        PdfGeneration::PdfText.extract(pdf), labels: printed_labels(expected)
      )
      mismatches(invoice_id: invoice.id, printed:, expected:)
    end

    # The labels the template prints in front of each total, read in the same
    # locale the template renders in.
    def printed_labels(expected)
      {
        sub_total: I18n.t("pdfs.invoices.sub_total"),
        total: I18n.t("pdfs.invoices.total_due"),
        discount: I18n.t("pdfs.invoices.discount"),
        taxes: expected.fetch(:taxes).map(&:first)
      }
    end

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
    # them in does not matter, while a changed or missing row does, and so
    # does a repeated row under an expected label. The PDF text has no row
    # markup, so only rows under expected labels are read: a tax row printed
    # under any other label is not seen here. A wrong grand total still fails.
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
