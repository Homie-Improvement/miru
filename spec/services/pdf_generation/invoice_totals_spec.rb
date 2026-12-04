# frozen_string_literal: true

require "rails_helper"

RSpec.describe PdfGeneration::InvoiceTotals do
  context "more tests 2" do
    # "With the template changed to print a wrong grand total, the money check fails, naming the invoice and the printed and expected totals."
    # The expected side must come from the invoice, so a template printing the sub-total as the total cannot agree with it.
    it "printed_rows expects the computed grand total on the total due line, not the sub-total, for a taxed invoice with no discount" do
      company = create(:company)
      invoice = create(:invoice_with_invoice_line_items, company:, length: 1)
      invoice.invoice_taxes.delete_all
      invoice.update_columns(tax: BigDecimal("8.75"), discount: 0)
      invoice.reload
      totals = PdfGeneration::InvoiceService.printed_totals(invoice)
      expect(totals.fetch(:total)).not_to eq(totals.fetch(:sub_total))

      rows = described_class.new(invoice).printed_rows

      expect(rows.keys).to eq(%i[sub_total tax_0 total])
      expect(rows.fetch(:sub_total)).to eq("#{I18n.t('pdfs.invoices.sub_total')} #{totals.fetch(:sub_total)}")
      expect(rows.fetch(:tax_0)).to eq("#{I18n.t('pdfs.invoices.tax')} #{totals.fetch(:invoice_tax)}")
      expect(rows.fetch(:total)).to eq("#{I18n.t('pdfs.invoices.total_due')} #{totals.fetch(:total)}")
    end
  end

  context "more tests 3" do
    # "The money check reads the totals from the rendered invoice PDF (the document a client receives), before and after each transfer (cutover, rollback, re-cutover), as AC2 and section 10.4 ask."
    it "printed_rows lists sub-total, negative discount, each invoice tax in order, then total for a discounted invoice with two taxes" do
      company = create(:company)
      invoice = create(:invoice_with_invoice_line_items, company:, length: 1)
      invoice.invoice_taxes.delete_all
      # No tax configuration: the model would otherwise copy the configuration's name over "State".
      untied_tax = { tax_configuration: nil, name: "State", calculation_method: :flat }
      first_tax = create(:invoice_tax, invoice:, **untied_tax, value: BigDecimal("7"), amount: BigDecimal("7"))
      second_tax = create(:invoice_tax, invoice:, **untied_tax, value: BigDecimal("3"), amount: BigDecimal("3"))
      invoice.update_columns(tax: BigDecimal("10"), discount: BigDecimal("5"))
      invoice.reload
      totals = PdfGeneration::InvoiceService.printed_totals(invoice)
      tax_amounts = totals.fetch(:invoice_taxes).to_h { |tax| [tax.fetch(:id), tax.fetch(:amount)] }

      rows = described_class.new(invoice).printed_rows

      # Two taxes with the same name stay two rows, one per invoice_taxes row.
      expect(rows.keys).to eq(%i[sub_total discount tax_0 tax_1 total])
      expect(rows.fetch(:discount)).to eq("#{I18n.t('pdfs.invoices.discount')} -#{totals.fetch(:invoice_discount)}")
      expect(rows.fetch(:tax_0)).to eq("State #{tax_amounts.fetch(first_tax.id)}")
      expect(rows.fetch(:tax_1)).to eq("State #{tax_amounts.fetch(second_tax.id)}")
      expect(rows.fetch(:total)).to eq("#{I18n.t('pdfs.invoices.total_due')} #{totals.fetch(:total)}")
    end
  end

  context "when the invoice has no discount and no tax" do
    it "printed_rows leaves out the discount and tax rows the template does not print" do
      company = create(:company)
      invoice = create(:invoice_with_invoice_line_items, company:, length: 1)
      invoice.invoice_taxes.delete_all
      invoice.update_columns(tax: 0, discount: 0)
      invoice.reload

      expect(described_class.new(invoice).printed_rows.keys).to eq(%i[sub_total total])
    end
  end
end
