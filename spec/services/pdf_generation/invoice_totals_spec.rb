# frozen_string_literal: true

require "rails_helper"

RSpec.describe PdfGeneration::InvoiceTotals do
  it "expects subtotal plus tax minus discount as the grand total, a tax row when no invoice taxes exist, and no discount when it is zero" do
    company = create(:company)
    client = create(:client, company:)
    invoice = create(:invoice, client:, company:, amount: 1000, tax: 100, discount: 50, currency: "USD")
    create(:invoice_line_item, invoice:, timesheet_entry: nil, quantity: 600, rate: 100)
    invoice.reload
    subtotal = invoice.invoice_line_items.total_cost_of_all_line_items
    money = ->(amount) { FormatAmountService.new("USD", amount).process }

    expected = described_class.new(invoice).expected_print

    expect(expected).to eq(
      sub_total: money.call(subtotal),
      total: money.call(subtotal + 100 - 50),
      discount: money.call(invoice.discount),
      taxes: [[I18n.t("pdfs.invoices.tax"), money.call(invoice.tax)]]
    )

    invoice.update_columns(discount: 0)
    expect(described_class.new(invoice.reload).expected_print[:discount]).to be_nil
  end
end
