# frozen_string_literal: true

require "rails_helper"

RSpec.describe PdfGeneration::PrintedTotalsReader do
  context "more tests 2" do
    # "With the template changed to print a wrong grand total, the money check fails, naming the invoice and the printed and expected totals."
    # Two grand totals means the reader cannot tell which one the client trusts, so it must not pick one.
    it "read gives a nil total when the PDF text prints two total due lines" do
      sub_total_label = I18n.t("pdfs.invoices.sub_total")
      total_label = I18n.t("pdfs.invoices.total_due")
      expected_rows = {
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "Sales Tax $8.75",
        total: "#{total_label} $108.75"
      }
      text = [
        "Invoice 42",
        "#{sub_total_label}   $100.00",
        "Sales Tax  $8.75",
        "#{total_label}  $108.75",
        "#{total_label}  $100.00"
      ].join("\n")

      read = described_class.read(text, expected_rows)

      expect(read[:total]).to be_nil
    end
  end

  context "more tests 3" do
    # "The money check reads the totals from the rendered invoice PDF (the document a client receives), before and after each transfer (cutover, rollback, re-cutover), as AC2 and section 10.4 ask."
    # A discount the invoice should print but the PDF dropped must be read as missing, not as a pass.
    it "read gives a nil discount when the expected discount line is missing from the PDF text" do
      sub_total_label = I18n.t("pdfs.invoices.sub_total")
      discount_label = I18n.t("pdfs.invoices.discount")
      total_label = I18n.t("pdfs.invoices.total_due")
      expected_rows = {
        sub_total: "#{sub_total_label} $100.00",
        discount: "#{discount_label} -$5.00",
        total: "#{total_label} $95.00"
      }
      text = ["#{sub_total_label} $100.00", "#{total_label} $95.00"].join("\n")

      read = described_class.read(text, expected_rows)

      expect(read).to have_key(:discount)
      expect(read[:discount]).to be_nil
      expect(read[:sub_total]).to eq("#{sub_total_label} $100.00")
    end
  end

  context "when reading the totals block in print order" do
    let(:sub_total_label) { I18n.t("pdfs.invoices.sub_total") }
    let(:discount_label) { I18n.t("pdfs.invoices.discount") }
    let(:total_label) { I18n.t("pdfs.invoices.total_due") }

    it "reads sub-total, discount, two same-named taxes and total in order with whitespace collapsed" do
      expected_rows = {
        sub_total: "#{sub_total_label} $100.00",
        discount: "#{discount_label} -$5.00",
        tax_0: "State $7.00",
        tax_1: "State $3.00",
        total: "#{total_label} $105.00"
      }
      text = [
        "Rate   Qty   Line Total",
        "#{sub_total_label}     $100.00",
        "#{discount_label}  -$5.00",
        "State\t$7.00",
        "State   $3.00",
        "#{total_label}    $105.00",
        "Thank you"
      ].join("\n")

      expect(described_class.read(text, expected_rows)).to eq(expected_rows)
    end

    it "reads nothing when the PDF text has no sub-total line" do
      expected_rows = { sub_total: "#{sub_total_label} $100.00", total: "#{total_label} $100.00" }

      expect(described_class.read("Invoice 42\n#{total_label} $100.00", expected_rows)).to eq({})
    end

    it "gives a nil total when a second total-due line prints above the sub-total line" do
      expected_rows = { sub_total: "#{sub_total_label} $100.00", total: "#{total_label} $108.75" }
      text = [
        "#{total_label} $100.00",
        "#{sub_total_label} $100.00",
        "#{total_label} $108.75"
      ].join("\n")

      expect(described_class.read(text, expected_rows)).to eq(sub_total: "#{sub_total_label} $100.00", total: nil)
    end

    it "reads a total-due value printed on the line below its bare label as the total row" do
      expected_rows = { sub_total: "#{sub_total_label} $100.00", total: "#{total_label} $108.75" }
      text = ["#{sub_total_label} $100.00", total_label, "$108.75", "Thank you"].join("\n")

      expect(described_class.read(text, expected_rows)).to eq(expected_rows)
    end

    it "keeps a printed line the invoice should not print under an unexpected row name" do
      expected_rows = { sub_total: "#{sub_total_label} $100.00", total: "#{total_label} $100.00" }
      text = ["#{sub_total_label} $100.00", "#{discount_label} -$0.00", "#{total_label} $100.00"].join("\n")

      expect(described_class.read(text, expected_rows)).to eq(
        sub_total: "#{sub_total_label} $100.00", unexpected_0: "#{discount_label} -$0.00",
        total: "#{total_label} $100.00"
      )
    end
  end
end
