# frozen_string_literal: true

require "rails_helper"

RSpec.describe PdfGeneration::PrintedInvoiceText do
  context "more tests 2" do
    it "reads each printed total by its label, strips the discount sign and returns nil for a missing or conflicting total" do
      labels = { sub_total: "Sub total", total: "Total due", discount: "Discount", taxes: ["GST"] }
      # The tax row comes before the discount row here, so a reader that goes by position would pair them wrongly.
      text = "Sub total   $600.00\nGST  $10.00\nDiscount  -$50.00\nTotal due   $560.00\n"

      expect(described_class.read(text, labels:)).to eq(
        sub_total: "$600.00", total: "$560.00", discount: "$50.00", taxes: [["GST", "$10.00"]]
      )

      without_total = described_class.read("Sub total $600.00\nGST $10.00\n", labels:)
      expect(without_total[:total]).to be_nil
      expect(without_total[:discount]).to be_nil

      conflicting = described_class.read("Sub total $600.00\nTotal due $560.00\nTotal due $600.00\n", labels:)
      expect(conflicting[:total]).to be_nil
    end
  end

  context "with an expected tax label the PDF does not print" do
    it "reads that tax row as nil and a missing discount as nil" do
      labels = { sub_total: "Sub total", total: "Total due", discount: "Discount", taxes: ["GST", "PST"] }
      text = "Sub total $100.00\nPST $10.00\nTotal due $110.00\n"

      expect(described_class.read(text, labels:)).to eq(
        sub_total: "$100.00", total: "$110.00", discount: nil, taxes: [["GST", nil], ["PST", "$10.00"]]
      )
    end
  end

  context "more tests 3" do
    # "With the template changed to print a wrong grand total, the money check fails, naming the invoice and the printed and expected totals."
    it "reads the wrong grand total a broken template prints, not the expected one" do
      labels = { sub_total: "Sub total", total: "Total due", discount: "Discount", taxes: ["Tax"] }
      text = "Sub total $600.00\nTax $52.50\nTotal due $600.00\n"

      printed = described_class.read(text, labels:)

      expect(printed[:total]).to eq("$600.00")
      expect(printed[:taxes]).to eq([["Tax", "$52.50"]])
    end
  end
end
