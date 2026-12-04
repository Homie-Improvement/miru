# frozen_string_literal: true

require "rails_helper"
require "fileutils"
require "tmpdir"

RSpec.describe Timekeeping::PrintedTotalsCheck do
  context "more tests 10" do
    context "with the two seeded businesses and a template that prints the sub-total as the grand total", :two_tenant_seed do
      it "verify! for one seeded company reports only that company's invoices when the template prints a wrong grand total" do
        saved_view_paths = ActionController::Base.view_paths
        dir = Dir.mktmpdir
        begin
          FileUtils.mkdir_p(File.join(dir, "pdfs"))
          source = Rails.root.join("app/views/pdfs/invoices.html.erb").read
          broken = source.gsub(
            "<span class=\"totals-grand-value\"><%= total %></span>",
            "<span class=\"totals-grand-value\"><%= sub_total %></span>"
          )
          expect(broken).not_to eq(source)
          File.write(File.join(dir, "pdfs", "invoices.html.erb"), broken)
          ActionController::Base.prepend_view_path(dir)

          own_invoice_ids = Invoice.where(company_id: fork_and_leaf.id).pluck(:id)
          other_invoice_ids = Invoice.where(company_id: copper_kettle.id).pluck(:id)
          expect(own_invoice_ids).not_to be_empty
          expect(other_invoice_ids).not_to be_empty

          # "With the template changed to print a wrong grand total, the money check fails, naming the invoice and the printed and expected totals."
          error = nil
          expect do
            described_class.verify!(company_id: fork_and_leaf.id)
          rescue described_class::Mismatched => e
            error = e
            raise
          end.to raise_error(described_class::Mismatched)

          reported_ids = error.mismatches.map(&:invoice_id).uniq
          # A check run for one company must name only that company's invoices.
          expect(reported_ids).not_to be_empty
          expect(reported_ids - own_invoice_ids).to eq([])
          expect(reported_ids & other_invoice_ids).to eq([])
        ensure
          ActionController::Base.view_paths = saved_view_paths
          FileUtils.remove_entry(dir)
        end
      end
    end
  end

  context "more tests 11" do
    # "With the template changed to print a wrong grand total, the money check fails, naming the invoice and the printed and expected totals."
    it "reports a one-cent difference in the printed grand total as one mismatch naming the invoice and both totals" do
      expected = { sub_total: "$1,000.00", total: "$1,087.50", discount: nil, taxes: [["Sales tax", "$87.50"]] }
      printed = expected.merge(total: "$1,087.51")

      mismatches = described_class.mismatches(invoice_id: 42, printed:, expected:)

      expect(mismatches.size).to eq(1)
      mismatch = mismatches.first
      expect(mismatch.invoice_id).to eq(42)
      expect(mismatch.field).to eq(:total)
      expect(mismatch.printed).to eq("$1,087.51")
      expect(mismatch.expected).to eq("$1,087.50")
    end
  end

  context "more tests 12" do
    it "accepts an absent discount when none is expected but fails a missing grand total" do
      expected = { sub_total: "$500.00", total: "$543.75", discount: nil, taxes: [["Sales tax", "$43.75"]] }

      expect(described_class.mismatches(invoice_id: 7, printed: expected.dup, expected:)).to eq([])

      missing_total = described_class.mismatches(invoice_id: 7, printed: expected.merge(total: nil), expected:)
      expect(missing_total.map { |mismatch| [mismatch.invoice_id, mismatch.field, mismatch.printed, mismatch.expected] })
        .to eq([[7, :total, nil, "$543.75"]])

      unexpected_discount = described_class.mismatches(invoice_id: 7, printed: expected.merge(discount: "$10.00"), expected:)
      expect(unexpected_discount.map(&:field)).to eq([:discount])
    end
  end

  context "more tests 13" do
    context "with the seeded businesses and a template that prints the wrong grand total", :two_tenant_seed do
      # "With the template changed to print a wrong grand total, the money check fails, naming the invoice and the printed and expected totals."
      it "fails when the invoice PDF prints the sub-total as the grand total, naming the invoice and the printed and expected totals" do
        invoice = Invoice.where(company_id: fork_and_leaf.id).where("tax > 0").joins(:invoice_line_items).order(:id).first!
        totals = PdfGeneration::InvoiceTotals.new(invoice).printed
        expect(totals.fetch(:sub_total)).not_to eq(totals.fetch(:total))

        saved_view_paths = ActionController::Base.view_paths
        dir = Dir.mktmpdir
        begin
          FileUtils.mkdir_p(File.join(dir, "pdfs"))
          source = Rails.root.join("app/views/pdfs/invoices.html.erb").read
          grand_total = '<span class="totals-grand-value"><%= total %></span>'
          expect(source).to include(grand_total)
          File.write(File.join(dir, "pdfs", "invoices.html.erb"),
                     source.sub(grand_total, '<span class="totals-grand-value"><%= sub_total %></span>'))
          ActionController::Base.prepend_view_path(dir)

          expect { described_class.verify!(company_id: fork_and_leaf.id) }
            .to raise_error(described_class::Mismatched) { |error|
              mismatch = error.mismatches.find { |item| item.invoice_id == invoice.id && item.field == :total }
              expect(mismatch).not_to be_nil
              expect(mismatch.printed).to eq(totals.fetch(:sub_total))
              expect(mismatch.expected).to eq(totals.fetch(:total))
              expect(error.message).to include(invoice.id.to_s, totals.fetch(:sub_total), totals.fetch(:total))
            }
        ensure
          ActionController::Base.view_paths = saved_view_paths
          FileUtils.remove_entry(dir)
        end
      end
    end
  end

  context "more tests 14" do
    context "with the seeded businesses and the real invoice template", :two_tenant_seed do
      # "The money check reads the totals from the rendered invoice PDF (the document a client receives), before and after each transfer (cutover, rollback, re-cutover), as AC2 and section 10.4 ask."
      it "passes for both seeded companies when the real template prints every total, with and without a discount" do
        company_ids = [fork_and_leaf.id, copper_kettle.id]
        invoices = Invoice.where(company_id: company_ids)
        expect(invoices.where("discount > 0")).to exist
        expect(invoices.where("discount IS NULL OR discount = 0")).to exist

        company_ids.each do |company_id|
          expect(described_class.verify!(company_id:)).to be_nil
        end
      end
    end
  end

  context "more tests 15" do
    # "With the template changed to print a wrong grand total, the money check fails, naming the invoice and the printed and expected totals."
    # A template that drops the total-due row prints no total at all; reading that as nil on both
    # sides of a before/after compare would pass silently.
    it "reports a grand total missing from the printed PDF as a mismatch naming the invoice, never as equal" do
      expected = { sub_total: "$100.00", total: "$108.75", discount: nil, taxes: [["Tax", "$8.75"]] }
      printed = { sub_total: "$100.00", total: nil, discount: nil, taxes: [["Tax", "$8.75"]] }

      mismatches = described_class.mismatches(invoice_id: 42, printed:, expected:)

      expect(mismatches.size).to eq(1)
      mismatch = mismatches.first
      expect(mismatch.invoice_id).to eq(42)
      expect(mismatch.field).to eq(:total)
      expect(mismatch.printed).to be_nil
      expect(mismatch.expected).to eq("$108.75")
    end
  end

  context "more tests 16" do
    # "With the template changed to print a wrong grand total, the money check fails, naming the invoice and the printed and expected totals."
    it "reports a one-cent difference in the printed grand total with both values" do
      expected = { sub_total: "$100.00", total: "$108.75", discount: nil, taxes: [["Tax", "$8.75"]] }
      printed = expected.merge(total: "$108.76")

      mismatches = described_class.mismatches(invoice_id: 7, printed:, expected:)

      expect(mismatches.map { |m| [m.invoice_id, m.field, m.printed, m.expected] })
        .to eq([[7, :total, "$108.76", "$108.75"]])
    end
  end

  context "more tests 17" do
    # "With the template changed to print a wrong grand total, the money check fails, naming the invoice and the printed and expected totals."
    # This is the issue's own reproduction: the template prints the sub-total as the grand total on a taxed invoice.
    it "reports a printed sub-total swapped into the grand total slot even when the sub-total row is right" do
      expected = { sub_total: "$1,000.00", total: "$1,087.50", discount: nil, taxes: [["Tax", "$87.50"]] }
      printed = expected.merge(total: "$1,000.00")

      mismatches = described_class.mismatches(invoice_id: 11, printed:, expected:)

      expect(mismatches.map(&:field)).to eq([:total])
      expect(mismatches.first.printed).to eq("$1,000.00")
      expect(mismatches.first.expected).to eq("$1,087.50")
    end
  end

  context "more tests 18" do
    # "The money check reads the totals from the rendered invoice PDF (the document a client receives), before and after each transfer (cutover, rollback, re-cutover), as AC2 and section 10.4 ask."
    it "reports a dropped tax row and a discount printed where none is owed, but accepts a discount absent on both sides" do
      expected = { sub_total: "$100.00", total: "$108.75", discount: nil, taxes: [["Tax", "$8.75"]] }

      expect(described_class.mismatches(invoice_id: 3, printed: expected, expected:)).to eq([])

      dropped_tax = expected.merge(taxes: [])
      expect(described_class.mismatches(invoice_id: 3, printed: dropped_tax, expected:)).not_to be_empty

      stray_discount = expected.merge(discount: "$5.00")
      stray = described_class.mismatches(invoice_id: 3, printed: stray_discount, expected:)
      expect(stray.map { |m| [m.field, m.printed, m.expected] }).to eq([[:discount, "$5.00", nil]])
    end
  end

  context "with tax rows and discounts compared by value" do
    let(:expected_print) do
      { sub_total: "$100.00", total: "$115.00", discount: nil, taxes: [["GST", "$5.00"], ["PST", "$10.00"]] }
    end

    it "accepts tax rows printed in another order" do
      printed = expected_print.merge(taxes: [["PST", "$10.00"], ["GST", "$5.00"]])

      expect(described_class.mismatches(invoice_id: 5, printed:, expected: expected_print)).to eq([])
    end

    it "reports an expected tax row the PDF does not print" do
      printed = expected_print.merge(taxes: [["GST", "$5.00"], ["PST", nil]])

      expect(described_class.mismatches(invoice_id: 5, printed:, expected: expected_print).map(&:field)).to eq([:taxes])
    end

    it "reports a discount the invoice owes but the PDF does not print" do
      expected = expected_print.merge(discount: "$10.00")

      mismatches = described_class.mismatches(invoice_id: 5, printed: expected.merge(discount: nil), expected:)

      expect(mismatches.map { |m| [m.field, m.printed, m.expected] }).to eq([[:discount, nil, "$10.00"]])
    end
  end

  context "more tests 19" do
    context "with the seeded businesses and a broken invoice template", :two_tenant_seed do
      # "With the template changed to print a wrong grand total, the money check fails, naming the invoice and the printed and expected totals."
      it "fails on a real template that prints the sub-total as the grand total, naming the invoice and both totals" do
        invoice = Invoice.where(company_id: fork_and_leaf.id).joins(:invoice_line_items).order(:id).first
        totals = PdfGeneration::InvoiceService.printed_totals(invoice)
        # Only a taxed or discounted invoice prints a total different from its sub-total.
        expect(totals.fetch(:total)).not_to eq(totals.fetch(:sub_total))

        saved_view_paths = ActionController::Base.view_paths
        Dir.mktmpdir do |dir|
          FileUtils.mkdir_p(File.join(dir, "pdfs"))
          source = Rails.root.join("app/views/pdfs/invoices.html.erb").read
          grand = '<span class="totals-grand-value"><%= total %></span>'
          expect(source).to include(grand)
          File.write(File.join(dir, "pdfs", "invoices.html.erb"),
                     source.sub(grand, '<span class="totals-grand-value"><%= sub_total %></span>'))
          ActionController::Base.prepend_view_path(dir)

          expect { described_class.verify!(company_id: fork_and_leaf.id) }
            .to raise_error(Timekeeping::PrintedTotalsCheck::Mismatched) { |error|
              mismatch = error.mismatches.find { |m| m.invoice_id == invoice.id && m.field == :total }
              expect(mismatch).not_to be_nil
              expect(mismatch.printed).to eq(totals.fetch(:sub_total))
              expect(mismatch.expected).to eq(totals.fetch(:total))
              expect(error.message).to include(invoice.id.to_s, totals.fetch(:sub_total), totals.fetch(:total))
            }
        ensure
          ActionController::Base.view_paths = saved_view_paths
        end
      end
    end
  end

  context "more tests 20" do
    context "with the seeded businesses and a template that hides its grand total", :two_tenant_seed do
      # "The money check reads the totals from the rendered invoice PDF (the document a client receives), before and after each transfer (cutover, rollback, re-cutover), as AC2 and section 10.4 ask."
      # The client never sees text hidden by CSS, so a check that reads the template's HTML instead of the PDF would pass here.
      it "fails when the template hides the right grand total with CSS and shows the sub-total beside it" do
        invoice = Invoice.where(company_id: fork_and_leaf.id).joins(:invoice_line_items).order(:id).first
        totals = PdfGeneration::InvoiceService.printed_totals(invoice)
        expect(totals.fetch(:total)).not_to eq(totals.fetch(:sub_total))

        saved_view_paths = ActionController::Base.view_paths
        Dir.mktmpdir do |dir|
          FileUtils.mkdir_p(File.join(dir, "pdfs"))
          source = Rails.root.join("app/views/pdfs/invoices.html.erb").read
          grand = '<span class="totals-grand-value"><%= total %></span>'
          hidden = '<span class="totals-grand-value"><span style="display:none"><%= total %></span><%= sub_total %></span>'
          File.write(File.join(dir, "pdfs", "invoices.html.erb"), source.sub(grand, hidden))
          ActionController::Base.prepend_view_path(dir)

          expect { described_class.verify!(company_id: fork_and_leaf.id) }
            .to raise_error(Timekeeping::PrintedTotalsCheck::Mismatched) { |error|
              expect(error.mismatches.map(&:invoice_id)).to include(invoice.id)
            }
        ensure
          ActionController::Base.view_paths = saved_view_paths
        end
      end
    end
  end
end
