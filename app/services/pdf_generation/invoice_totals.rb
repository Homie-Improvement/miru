# frozen_string_literal: true

module PdfGeneration
  # The money values the invoice PDF prints, computed from the invoice alone.
  # It renders nothing, so callers that only need the printed totals (such as
  # a financial snapshot) can read them without building the PDF.
  class InvoiceTotals
    attr_reader :invoice

    def initialize(invoice)
      @invoice = invoice
    end

    # Formatted strings exactly as the PDF prints them. Each invoice tax also
    # carries its id so callers can key it; the PDF itself shows name and amount.
    def printed
      # Read the subtotal once so the printed total is always derived from the
      # printed subtotal, even if line items change between two reads.
      printed_subtotal = subtotal
      {
        **formatted_invoice_amounts,
        sub_total: format_currency(printed_subtotal),
        total: format_currency(total(printed_subtotal)),
        invoice_taxes: printed_invoice_taxes
      }
    end

    # The totals lines the invoice PDF should print, in print order, each as
    # "label value". It follows the conditions of the totals block in
    # app/views/pdfs/invoices.html.erb, so rows the template leaves out (a zero
    # discount, no tax) are left out here too. The money check compares these
    # with the lines read from the printed PDF.
    def printed_rows
      totals = printed
      {
        sub_total: row(I18n.t("pdfs.invoices.sub_total"), totals.fetch(:sub_total)),
        **discount_row(totals),
        **tax_rows(totals),
        total: row(I18n.t("pdfs.invoices.total_due"), totals.fetch(:total))
      }.freeze
    end

    def subtotal
      invoice.invoice_line_items.total_cost_of_all_line_items
    end

    def total(subtotal = self.subtotal)
      tax = invoice.tax || 0
      discount = invoice.discount || 0
      subtotal + tax - discount
    end

    private

      def discount_row(totals)
        return {} unless positive?(invoice.discount)

        { discount: row(I18n.t("pdfs.invoices.discount"), "-#{totals.fetch(:invoice_discount)}") }
      end

      def tax_rows(totals)
        invoice_taxes = totals.fetch(:invoice_taxes)
        if invoice_taxes.any?
          invoice_taxes.each_with_index.to_h do |invoice_tax, index|
            [:"tax_#{index}", row(invoice_tax.fetch(:name), invoice_tax.fetch(:amount))]
          end
        elsif positive?(invoice.tax)
          { tax_0: row(I18n.t("pdfs.invoices.tax"), totals.fetch(:invoice_tax)) }
        else
          {}
        end
      end

      def positive?(amount)
        amount.present? && amount.positive?
      end

      # The PDF text collapses runs of whitespace, so the expected line does too.
      def row(label, value)
        "#{label} #{value}".squish
      end

      def printed_invoice_taxes
        invoice.invoice_taxes.map do |invoice_tax|
          {
            id: invoice_tax.id,
            name: invoice_tax.name,
            amount: format_currency(invoice_tax.amount)
          }
        end
      end

      def formatted_invoice_amounts
        {
          invoice_amount: format_currency(invoice.amount),
          invoice_tax: format_currency(invoice.tax),
          invoice_amount_due: format_currency(invoice.amount_due),
          invoice_amount_paid: format_currency(invoice.amount_paid),
          invoice_discount: format_currency(invoice.discount)
        }
      end

      def format_currency(amount)
        FormatAmountService.new(invoice.currency, amount).process
      end
  end
end
