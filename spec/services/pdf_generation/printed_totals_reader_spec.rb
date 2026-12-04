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

  context "more tests 10" do
    # "A wrapped label makes the invoice fail with its name; it cannot let a wrong total pass."
    # Joining the label's lines must use the printed amount, never the expected one.
    it "reads a wrapped tax label with a wrong amount as one tax row that keeps the printed wrong amount" do
      sub_total_label = I18n.t("pdfs.invoices.sub_total")
      total_label = I18n.t("pdfs.invoices.total_due")
      expected_rows = {
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $8.75",
        total: "#{total_label} $108.75"
      }
      text = [
        "#{sub_total_label} $100.00",
        "New York State and Local $9.99",
        "Sales and Use Tax",
        "#{total_label} $108.75"
      ].join("\n")

      read = described_class.read(text, expected_rows)

      expect(read).to eq(
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $9.99",
        total: "#{total_label} $108.75"
      )
      expect(read[:tax_0]).not_to eq(expected_rows[:tax_0])
    end
  end

  context "more tests 11" do
    # "A wrapped label makes the invoice fail with its name; it cannot let a wrong total pass."
    # A line that does not continue the expected label must stay visible as an extra printed row.
    it "keeps a stray line after a wrapped tax label as an unexpected row instead of joining it" do
      sub_total_label = I18n.t("pdfs.invoices.sub_total")
      total_label = I18n.t("pdfs.invoices.total_due")
      expected_rows = {
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $8.75",
        total: "#{total_label} $108.75"
      }
      text = [
        "#{sub_total_label} $100.00",
        "New York State and Local $8.75",
        "Sales and Use Tax",
        "Late fee $25.00",
        "#{total_label} $108.75"
      ].join("\n")

      expect(described_class.read(text, expected_rows)).to eq(
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $8.75",
        unexpected_0: "Late fee $25.00",
        total: "#{total_label} $108.75"
      )
    end
  end

  context "more tests 12" do
    # "A totals block whose tax label, such as `New York State and Local Sales and Use Tax`, wraps onto two lines in the PDF text reads as one tax row equal to the expected row, and FinancialSnapshot.misprints reports no misprint for it."
    it "reads a tax label wrapped onto two lines with the value on the first line as one tax row" do
      sub_total_label = I18n.t("pdfs.invoices.sub_total")
      total_label = I18n.t("pdfs.invoices.total_due")
      expected_rows = {
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $8.75",
        total: "#{total_label} $108.75"
      }
      text = [
        "#{sub_total_label} $100.00",
        "New York State and Local   $8.75",
        "Sales and Use Tax",
        "#{total_label} $108.75"
      ].join("\n")

      expect(described_class.read(text, expected_rows)).to eq(expected_rows)
    end
  end

  context "more tests 13" do
    # "A totals block whose tax label, such as `New York State and Local Sales and Use Tax`, wraps onto two lines in the PDF text reads as one tax row equal to the expected row, and FinancialSnapshot.misprints reports no misprint for it."
    it "reads a tax label wrapped onto two lines with the value on the last line as one tax row" do
      sub_total_label = I18n.t("pdfs.invoices.sub_total")
      total_label = I18n.t("pdfs.invoices.total_due")
      expected_rows = {
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $8.75",
        total: "#{total_label} $108.75"
      }
      text = [
        "#{sub_total_label} $100.00",
        "New York State and Local",
        "Sales and Use Tax $8.75",
        "#{total_label} $108.75"
      ].join("\n")

      expect(described_class.read(text, expected_rows)).to eq(expected_rows)
    end
  end

  context "more tests 14" do
    # "A wrapped label makes the invoice fail with its name; it cannot let a wrong total pass."
    it "reads a wrapped tax label with a wrong printed amount as one tax row carrying the printed amount" do
      sub_total_label = I18n.t("pdfs.invoices.sub_total")
      total_label = I18n.t("pdfs.invoices.total_due")
      expected_rows = {
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $8.75",
        total: "#{total_label} $108.75"
      }
      text = [
        "#{sub_total_label} $100.00",
        "New York State and Local $9.99",
        "Sales and Use Tax",
        "#{total_label} $108.75"
      ].join("\n")

      expect(described_class.read(text, expected_rows)).to eq(
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $9.99",
        total: "#{total_label} $108.75"
      )
    end
  end

  context "more tests 15" do
    it "keeps a stray line after a wrapped tax label as an unexpected row" do
      sub_total_label = I18n.t("pdfs.invoices.sub_total")
      total_label = I18n.t("pdfs.invoices.total_due")
      expected_rows = {
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $8.75",
        total: "#{total_label} $108.75"
      }
      text = [
        "#{sub_total_label} $100.00",
        "New York State and Local $8.75",
        "Sales and Use Tax",
        "Handling fee $2.00",
        "#{total_label} $108.75"
      ].join("\n")

      expect(described_class.read(text, expected_rows)).to eq(
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $8.75",
        unexpected_0: "Handling fee $2.00",
        total: "#{total_label} $108.75"
      )
    end
  end

  context "more tests 16" do
    it "reads a wrapped first tax and a second tax whose row equals the first label's continuation as their own rows" do
      sub_total_label = I18n.t("pdfs.invoices.sub_total")
      total_label = I18n.t("pdfs.invoices.total_due")
      expected_rows = {
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $8.75",
        tax_1: "Sales and Use Tax $8.75",
        total: "#{total_label} $117.50"
      }
      text = [
        "#{sub_total_label} $100.00",
        "New York State and Local",
        "Sales and Use Tax $8.75",
        "Sales and Use Tax $8.75",
        "#{total_label} $117.50"
      ].join("\n")

      expect(described_class.read(text, expected_rows)).to eq(expected_rows)
    end
  end

  context "more tests 17" do
    it "reads a tax label broken after a hyphen as one tax row" do
      sub_total_label = I18n.t("pdfs.invoices.sub_total")
      total_label = I18n.t("pdfs.invoices.total_due")
      expected_rows = {
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State-and-Local Sales and Use Tax $8.75",
        total: "#{total_label} $108.75"
      }
      text = [
        "#{sub_total_label} $100.00",
        "New York State- $8.75",
        "and-Local Sales and Use Tax",
        "#{total_label} $108.75"
      ].join("\n")

      expect(described_class.read(text, expected_rows)).to eq(expected_rows)
    end
  end

  context "more tests 18" do
    # "A totals block whose tax label, such as `New York State and Local Sales and Use Tax`, wraps onto two lines in
    # the PDF text reads as one tax row equal to the expected row, and FinancialSnapshot.misprints reports no misprint for it."
    it "read joins a wrapped tax label whose value prints on its first line into one tax row" do
      sub_total_label = I18n.t("pdfs.invoices.sub_total")
      total_label = I18n.t("pdfs.invoices.total_due")
      expected_rows = {
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $8.75",
        total: "#{total_label} $108.75"
      }
      text = [
        "#{sub_total_label} $100.00",
        "New York State and Local   $8.75",
        "Sales and Use Tax",
        "#{total_label} $108.75"
      ].join("\n")

      expect(described_class.read(text, expected_rows)).to eq(expected_rows)
    end
  end

  context "more tests 19" do
    # "A totals block whose tax label, such as `New York State and Local Sales and Use Tax`, wraps onto two lines in
    # the PDF text reads as one tax row equal to the expected row, and FinancialSnapshot.misprints reports no misprint for it."
    it "read joins a wrapped tax label whose value prints on its last line into one tax row" do
      sub_total_label = I18n.t("pdfs.invoices.sub_total")
      total_label = I18n.t("pdfs.invoices.total_due")
      expected_rows = {
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $8.75",
        total: "#{total_label} $108.75"
      }
      text = [
        "#{sub_total_label} $100.00",
        "New York State and Local",
        "Sales and Use Tax $8.75",
        "#{total_label} $108.75"
      ].join("\n")

      expect(described_class.read(text, expected_rows)).to eq(expected_rows)
    end
  end

  context "more tests 20" do
    # "A wrapped label makes the invoice fail with its name; it cannot let a wrong total pass."
    it "read keeps the printed wrong amount of a wrapped tax label in its one tax row" do
      sub_total_label = I18n.t("pdfs.invoices.sub_total")
      total_label = I18n.t("pdfs.invoices.total_due")
      expected_rows = {
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $8.75",
        total: "#{total_label} $108.75"
      }
      text = [
        "#{sub_total_label} $100.00",
        "New York State and Local $9.75",
        "Sales and Use Tax",
        "#{total_label} $108.75"
      ].join("\n")

      expect(described_class.read(text, expected_rows)).to eq(
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $9.75",
        total: "#{total_label} $108.75"
      )
    end
  end

  context "more tests 21" do
    # "A totals block whose tax label, such as `New York State and Local Sales and Use Tax`, wraps onto two lines in
    # the PDF text reads as one tax row equal to the expected row, and FinancialSnapshot.misprints reports no misprint for it."
    it "read keeps the second tax row in place when the first tax label wraps" do
      sub_total_label = I18n.t("pdfs.invoices.sub_total")
      total_label = I18n.t("pdfs.invoices.total_due")
      expected_rows = {
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $8.75",
        tax_1: "City Tax $1.00",
        total: "#{total_label} $109.75"
      }
      text = [
        "#{sub_total_label} $100.00",
        "New York State and Local $8.75",
        "Sales and Use Tax",
        "City Tax $1.00",
        "#{total_label} $109.75"
      ].join("\n")

      expect(described_class.read(text, expected_rows)).to eq(expected_rows)
    end
  end

  context "more tests 22" do
    # "A wrapped label makes the invoice fail with its name; it cannot let a wrong total pass."
    it "read keeps a stray line after a wrapped tax label as an unexpected row" do
      sub_total_label = I18n.t("pdfs.invoices.sub_total")
      total_label = I18n.t("pdfs.invoices.total_due")
      expected_rows = {
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $8.75",
        total: "#{total_label} $108.75"
      }
      text = [
        "#{sub_total_label} $100.00",
        "New York State and Local $8.75",
        "Sales and Use Tax",
        "Rounding $0.01",
        "#{total_label} $108.75"
      ].join("\n")

      expect(described_class.read(text, expected_rows)).to eq(
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $8.75",
        unexpected_0: "Rounding $0.01",
        total: "#{total_label} $108.75"
      )
    end
  end

  context "more tests 23" do
    # "A wrapped label makes the invoice fail with its name; it cannot let a wrong total pass."
    # The joined row must carry the printed amount, never the expected one, so the tax row alone differs.
    it "read keeps a wrong amount printed beside a wrapped tax label in that tax row without an unexpected row" do
      sub_total_label = I18n.t("pdfs.invoices.sub_total")
      total_label = I18n.t("pdfs.invoices.total_due")
      expected_rows = {
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $8.75",
        total: "#{total_label} $108.75"
      }
      text = [
        "#{sub_total_label} $100.00",
        "New York State and Local $9.99",
        "Sales and Use Tax",
        "#{total_label} $108.75"
      ].join("\n")

      expect(described_class.read(text, expected_rows)).to eq(
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $9.99",
        total: "#{total_label} $108.75"
      )
    end
  end

  context "more tests 24" do
    # "A wrapped label makes the invoice fail with its name; it cannot let a wrong total pass."
    it "read keeps a wrong amount printed on the last line of a wrapped tax label in that tax row" do
      sub_total_label = I18n.t("pdfs.invoices.sub_total")
      total_label = I18n.t("pdfs.invoices.total_due")
      expected_rows = {
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $8.75",
        total: "#{total_label} $108.75"
      }
      text = [
        "#{sub_total_label} $100.00",
        "New York State and Local",
        "Sales and Use Tax $9.99",
        "#{total_label} $108.75"
      ].join("\n")

      expect(described_class.read(text, expected_rows)).to eq(
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $9.99",
        total: "#{total_label} $108.75"
      )
    end
  end

  context "more tests 25" do
    # "if extraction splits the label, combine its lines before comparing logical totals rows."
    # Only the label's own continuation is combined; a line that does not continue it stays visible as extra.
    it "read keeps a stray line after a wrapped tax label as an unexpected row instead of joining it" do
      sub_total_label = I18n.t("pdfs.invoices.sub_total")
      total_label = I18n.t("pdfs.invoices.total_due")
      expected_rows = {
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $8.75",
        total: "#{total_label} $108.75"
      }
      text = [
        "#{sub_total_label} $100.00",
        "New York State and Local $8.75",
        "Sales and Use Tax",
        "Late fee $5.00",
        "#{total_label} $108.75"
      ].join("\n")

      expect(described_class.read(text, expected_rows)).to eq(
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $8.75",
        unexpected_0: "Late fee $5.00",
        total: "#{total_label} $108.75"
      )
    end
  end

  context "more tests 26" do
    # "A totals block whose tax label, such as `New York State and Local Sales and Use Tax`, wraps onto two lines
    # in the PDF text reads as one tax row equal to the expected row, and FinancialSnapshot.misprints reports no
    # misprint for it."
    # The continuation line also looks like the second tax's whole row; the first, incomplete row takes it.
    it "read joins a wrapped label continuation that equals the next tax row and still reads that next tax row" do
      sub_total_label = I18n.t("pdfs.invoices.sub_total")
      total_label = I18n.t("pdfs.invoices.total_due")
      expected_rows = {
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $8.75",
        tax_1: "Sales and Use Tax $8.75",
        total: "#{total_label} $117.50"
      }
      text = [
        "#{sub_total_label} $100.00",
        "New York State and Local",
        "Sales and Use Tax $8.75",
        "Sales and Use Tax $8.75",
        "#{total_label} $117.50"
      ].join("\n")

      expect(described_class.read(text, expected_rows)).to eq(expected_rows)
    end
  end

  context "more tests 27" do
    # "A wrapped label makes the invoice fail with its name; it cannot let a wrong total pass."
    it "read keeps a wrong amount beside a label wrapped after a hyphen in that tax row" do
      sub_total_label = I18n.t("pdfs.invoices.sub_total")
      total_label = I18n.t("pdfs.invoices.total_due")
      expected_rows = {
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State-and-Local Sales and Use Tax $8.75",
        total: "#{total_label} $108.75"
      }
      text = [
        "#{sub_total_label} $100.00",
        "New York State- $9.99",
        "and-Local Sales and Use Tax",
        "#{total_label} $108.75"
      ].join("\n")

      expect(described_class.read(text, expected_rows)).to eq(
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State-and-Local Sales and Use Tax $9.99",
        total: "#{total_label} $108.75"
      )
    end
  end

  context "when a tax label wraps among other rows" do
    let(:sub_total_label) { I18n.t("pdfs.invoices.sub_total") }
    let(:total_label) { I18n.t("pdfs.invoices.total_due") }

    it "does not join a whole printed row onto a complete row printed before it" do
      expected_rows = {
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "Sales Tax $1.00",
        total: "#{total_label} $101.00"
      }
      text = ["#{sub_total_label} $100.00", "Sales Tax $1.00", "Sales Tax $1.00", "#{total_label} $101.00"].join("\n")

      expect(described_class.read(text, expected_rows)).to eq(
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "Sales Tax $1.00",
        unexpected_0: "Sales Tax $1.00",
        total: "#{total_label} $101.00"
      )
    end

    it "reads two taxes whose names share a prefix as their own rows, even when the first amount is wrong" do
      expected_rows = {
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "Sales Tax $1.00",
        tax_1: "Sales Tax Local $2.00",
        total: "#{total_label} $103.00"
      }
      text = [
        "#{sub_total_label} $100.00",
        "Sales Tax $9.00",
        "Sales Tax Local $2.00",
        "#{total_label} $103.00"
      ].join("\n")

      expect(described_class.read(text, expected_rows)).to eq(expected_rows.merge(tax_0: "Sales Tax $9.00"))
    end

    it "reads a tax label wrapped over three lines as one tax row in either value layout" do
      expected_rows = {
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $8.75",
        total: "#{total_label} $108.75"
      }
      value_first = ["New York State $8.75", "and Local Sales", "and Use Tax"]
      value_last = ["New York State", "and Local Sales", "and Use Tax $8.75"]

      [value_first, value_last].each do |tax_lines|
        text = ["#{sub_total_label} $100.00", *tax_lines, "#{total_label} $108.75"].join("\n")

        expect(described_class.read(text, expected_rows)).to eq(expected_rows)
      end
    end

    it "keeps a label line that is not continued as its own row and the next line as unexpected" do
      expected_rows = {
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local Sales and Use Tax $8.75",
        total: "#{total_label} $108.75"
      }
      text = ["#{sub_total_label} $100.00", "New York State and Local", "Late fee $5.00", "#{total_label} $108.75"]
             .join("\n")

      expect(described_class.read(text, expected_rows)).to eq(
        sub_total: "#{sub_total_label} $100.00",
        tax_0: "New York State and Local",
        unexpected_0: "Late fee $5.00",
        total: "#{total_label} $108.75"
      )
    end
  end
end
