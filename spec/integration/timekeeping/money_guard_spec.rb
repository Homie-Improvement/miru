# frozen_string_literal: true

require "rails_helper"

# Runs the real cutover, rollback and re-cutover against the local demo
# runtime and proves each seeded company's invoice money is unchanged by them.
# All three handoffs share one example, because the runtime hooks empty the
# monolith after every example. The :integrated_runtime tag skips it unless
# the live flag is set (spec/support/timekeeping/integrated_runtime.rb), so the
# default suite skips it. .github/workflows/money_guard.yml sets the flag and
# runs it on every pull request that changes Timekeeping or invoice rendering.
RSpec.describe "Timekeeping money guard", :integrated_runtime, :two_tenant_seed, committed_data: true,
                                          owner_state: "legacy" do
  # "A test takes the financial snapshot of section 10.4 before and after the first cutover, a rollback and a re-cutover, with no user billing edit between them, and fails on any difference."
  it "keeps each seeded company's invoice money equal to its pre-cutover baseline across cutover, rollback and re-cutover, and reports a one-cent change" do
    company_ids = [fork_and_leaf.id, copper_kettle.id]
    # "Use `Timekeeping::FinancialSnapshot.take(company_id:)` and `.compare` once for each company, never a combined total."
    baselines = company_ids.index_with { |id| Timekeeping::FinancialSnapshot.take(company_id: id) }
    # A before/after compare cannot see a template that prints the same wrong
    # total every time, so each invoice PDF is also checked against the totals
    # it should print, before the first transfer and after each one.
    company_ids.each { |id| Timekeeping::PrintedTotalsCheck.verify!(company_id: id) }
    # "Each baseline must hold invoice values."
    baselines.each do |id, baseline|
      expect(baseline.fetch(:values).keys.map(&:first)).to include(:invoice), "company #{id} baseline holds no invoice"
    end

    with_live_handoff_integrations(@integrated_runtime) do
      %i[cutover rollback re_cutover].each do |direction|
        run_live_handoff(direction, company_ids:)
        # "Compare every later snapshot with the one taken before the first cutover, with exact equality."
        company_ids.each do |id|
          later = Timekeeping::FinancialSnapshot.take(company_id: id)
          expect(Timekeeping::FinancialSnapshot.compare(baselines.fetch(id), later)).to eq([]), "#{direction}, company #{id}"
          Timekeeping::PrintedTotalsCheck.verify!(company_id: id)
        end
      end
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
