# frozen_string_literal: true

require "rails_helper"

# Runs the real cutover, rollback and re-cutover against the local demo
# runtime and proves each seeded company's invoice money is unchanged by them,
# and that every invoice's printed PDF shows the totals it should.
# All three handoffs share one example, because the runtime hooks empty the
# monolith after every example. The :integrated_runtime tag skips it unless
# the live flag is set (spec/support/timekeeping/integrated_runtime.rb), so the
# default suite skips it; the timekeeping-runtime-live CI job sets the flag and
# runs it on every pull request.
RSpec.describe "Timekeeping money guard", :integrated_runtime, :two_tenant_seed, committed_data: true,
                                          owner_state: "legacy" do
  # spec/support/pdf_generation_stub.rb replaces Chrome with a fake PDF in every
  # example outside the PDF service specs. This check reads the real printed
  # PDF, so it needs the real browser.
  before { allow(Ferrum::Browser).to receive(:new).and_call_original }

  # Prints the invoice from its rendered HTML after the given change, so a
  # template defect can be shown without editing app/views/pdfs/invoices.html.erb.
  def money_guard_print_altered(invoice)
    service = PdfGeneration::InvoiceService.new(invoice)
    # HTML5 parsing keeps the template's own doctype, so Chrome lays the page out as it does for clients.
    document = Nokogiri::HTML5(service.html_content)
    yield document
    PdfGeneration::PdfText.extract(PdfGeneration::BaseService.new(document.to_html, service.options).process)
  end

  # The template prints the sub-total where the grand total belongs.
  def money_guard_sub_total_as_grand_total(document)
    document.at_css(".totals-grand-value").content = document.at_css(".totals-box .totals-row-value").text
  end

  # The markup keeps the correct grand total, but print CSS hides it and a
  # visible sibling prints the sub-total instead.
  def money_guard_grand_total_replaced_in_print(document)
    grand_total = document.at_css(".totals-grand-value")
    sub_total = document.at_css(".totals-box .totals-row-value").text
    style = Nokogiri::XML::Node.new("style", document)
    style.content = "@media print { .totals-grand-value { display: none !important; } }"
    document.at_css("head").add_child(style)
    forged = Nokogiri::XML::Node.new("span", document)
    forged["class"] = "money-guard-forged-total"
    forged.content = sub_total
    grand_total.add_next_sibling(forged)
  end

  # "A test takes the financial snapshot of section 10.4 before and after the first cutover, a rollback and a re-cutover, with no user billing edit between them, and fails on any difference."
  it "keeps each seeded company's invoice money equal to its pre-cutover baseline across cutover, rollback and re-cutover, and reports a one-cent change" do
    company_ids = [fork_and_leaf.id, copper_kettle.id]
    # "Use `Timekeeping::FinancialSnapshot.take(company_id:)` and `.compare` once for each company, never a combined total."
    baselines = company_ids.index_with { |id| Timekeeping::FinancialSnapshot.take(company_id: id) }
    # "Each baseline must hold invoice values."
    baselines.each do |id, baseline|
      expect(baseline.fetch(:values).keys.map(&:first)).to include(:invoice), "company #{id} baseline holds no invoice"
      expect(baseline.fetch(:values).keys.map(&:first)).to include(:printed_row), "company #{id} baseline printed nothing"
      expect(Timekeeping::FinancialSnapshot.misprints(baseline)).to eq([]), "baseline, company #{id}"
    end

    with_live_handoff_integrations(@integrated_runtime) do
      %i[cutover rollback re_cutover].each do |direction|
        run_live_handoff(direction, company_ids:)
        # "Compare every later snapshot with the one taken before the first cutover, with exact equality."
        company_ids.each do |id|
          later = Timekeeping::FinancialSnapshot.take(company_id: id)
          expect(Timekeeping::FinancialSnapshot.compare(baselines.fetch(id), later)).to eq([]), "#{direction}, company #{id}"
          # The printed PDF totals must equal the expected totals at every snapshot, not only match the baseline.
          expect(Timekeeping::FinancialSnapshot.misprints(later)).to eq([]), "#{direction} misprints, company #{id}"
        end
      end
    end

    # A wrong grand total in the printed PDF fails the check and names the
    # invoice, the printed total and the expected total. Seeded invoices carry
    # tax, so their sub-total differs from their total.
    invoice = Invoice.where(company_id: fork_and_leaf.id).order(:id).find do |candidate|
      totals = PdfGeneration::InvoiceTotals.new(candidate).printed
      totals.fetch(:sub_total) != totals.fetch(:total)
    end
    expect(invoice).not_to be_nil, "no seeded invoice whose sub-total differs from its total"
    totals = PdfGeneration::InvoiceTotals.new(invoice).printed
    total_due = I18n.t("pdfs.invoices.total_due")
    expected_misprint = Timekeeping::FinancialSnapshot::Misprint.new(
      company_id: fork_and_leaf.id, invoice_id: invoice.id, row: :total,
      printed: "#{total_due} #{totals.fetch(:sub_total)}", expected: "#{total_due} #{totals.fetch(:total)}"
    )

    %i[money_guard_sub_total_as_grand_total money_guard_grand_total_replaced_in_print].each do |defect|
      render = ->(printed_invoice) { money_guard_print_altered(printed_invoice) { |document| send(defect, document) } }
      misprints = Timekeeping::FinancialSnapshot.misprints(
        Timekeeping::FinancialSnapshot.take(company_id: fork_and_leaf.id, render:)
      )

      expect(misprints).to include(expected_misprint), defect.to_s
      expect(misprints.map(&:row).uniq).to eq([:total]), defect.to_s
    end

    # "Add a negative control: a one-cent change between snapshots is reported."
    # The PDF totals do not print outstanding_amount, so the stored value is
    # the only key the change moves.
    baseline, key = baselines.each_value.lazy.filter_map do |snapshot|
      found = snapshot.fetch(:values).keys.find { |kind, _id, field| kind == :invoice && field == :outstanding_amount }
      [snapshot, found] if found
    end.first
    old_value = baseline.fetch(:values).fetch(key)
    new_value = old_value + BigDecimal("0.01")
    changed = baseline.merge(values: baseline.fetch(:values).merge(key => new_value))

    expect(Timekeeping::FinancialSnapshot.compare(baseline, changed)).to eq([
      Timekeeping::FinancialSnapshot::Difference.new(
        company_id: baseline.fetch(:company_id), kind: :invoice, record_id: key[1], field: :outstanding_amount,
        old_value:, new_value:
      )
    ])
    expect(baseline.fetch(:values).fetch(key)).to eq(old_value)
  end
end
