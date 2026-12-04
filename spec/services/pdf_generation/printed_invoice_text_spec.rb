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

  context "with line item text that starts with a total's label" do
    it "reads only the totals printed from the sub-total row on" do
      labels = { sub_total: "Sub total", total: "Total due", discount: "Discount", taxes: ["Tax"] }
      text = "Discount for early payment 1 $50.00\nSub total of last month 2 $25.00\n" \
             "Sub total $75.00\nTax $6.56\nTotal due $81.56\n"

      expect(described_class.read(text, labels:)).to eq(
        sub_total: "$75.00", total: "$81.56", discount: nil, taxes: [["Tax", "$6.56"]]
      )
    end

    it "reads no total when the PDF prints no sub-total row" do
      labels = { sub_total: "Sub total", total: "Total due", discount: "Discount", taxes: ["Tax"] }

      expect(described_class.read("Tax $6.56\nTotal due $81.56\n", labels:)).to eq(
        sub_total: nil, total: nil, discount: nil, taxes: [["Tax", nil]]
      )
    end
  end

  context "with two taxes that share a name" do
    it "reads one row for each printed amount" do
      labels = { sub_total: "Sub total", total: "Total due", discount: "Discount", taxes: ["VAT", "VAT"] }
      text = "Sub total $100.00\nVAT $5.00\nVAT $2.00\nTotal due $107.00\n"

      expect(described_class.read(text, labels:)[:taxes]).to eq([["VAT", "$5.00"], ["VAT", "$2.00"]])
    end
  end

  context "with a tax label whose name is the start of another tax label" do
    it "reads each line under the longest label it starts with" do
      labels = { sub_total: "Sub total", total: "Total due", discount: "Discount", taxes: ["VAT", "VAT reduced"] }
      text = "Sub total $100.00\nVAT $5.00\nVAT reduced $2.00\nTotal due $107.00\n"

      expect(described_class.read(text, labels:)[:taxes]).to eq([["VAT", "$5.00"], ["VAT reduced", "$2.00"]])
    end
  end

  context "with a tax label that holds a run of spaces" do
    it "matches the single space the PDF prints and returns the squished label" do
      labels = { sub_total: "Sub total", total: "Total due", discount: "Discount", taxes: ["City  Tax"] }
      text = "Sub total $100.00\nCity Tax $5.00\nTotal due $105.00\n"

      expect(described_class.read(text, labels:)[:taxes]).to eq([["City Tax", "$5.00"]])
    end
  end
end
