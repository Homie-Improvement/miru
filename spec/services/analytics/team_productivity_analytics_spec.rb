# frozen_string_literal: true

require "rails_helper"

# The entries are arranged in the store that owns them in the selected owner
# state, all in one call before the first invoice line: in the timekeeping state
# a later arrangement reloads the live store and would drop the reservations the
# lines made. The analytics read the entries' projection rows. The live
# Timekeeping app reads company, user and project rows on its own connections,
# so the rows are committed.
RSpec.describe Analytics::TeamProductivityAnalytics, committed_data: true do
  describe "#process" do
    let(:company) { create(:company, base_currency: "USD", working_days: "5", working_hours: "40") }
    let(:client) { create(:client, company:) }
    let(:billable_project) { create(:project, client:, billable: true) }
    let(:internal_project) { create(:project, client:, billable: false) }
    let(:first_user) { create(:user, current_workspace: company) }
    let(:second_user) { create(:user, current_workspace: company) }
    let(:period_start) { Date.new(2026, 4, 6) }
    let(:period_end) { Date.new(2026, 4, 10) }

    before do
      create(:employment, company:, user: first_user, joined_at: Date.new(2026, 1, 1), resigned_at: nil)
      create(:employment, company:, user: second_user, joined_at: Date.new(2026, 1, 1), resigned_at: nil)

      billable_entry_one_id, billable_entry_two_id, = arrange_owned_entries(
        [
          { company:, user: first_user, project: billable_project, duration: 240, work_date: period_start,
            bill_status: "unbilled" },
          { company:, user: first_user, project: billable_project, duration: 120, work_date: period_start + 1.day,
            bill_status: "unbilled" },
          { company:, user: first_user, project: internal_project, duration: 120, work_date: period_start + 2.days,
            bill_status: "non_billable" }
        ]
      )

      invoice = create(
        :invoice,
        company:,
        client:,
        issue_date: period_start,
        due_date: period_end,
        status: :sent,
        amount: 600,
        amount_due: 600,
        base_currency_amount: 600
      )
      create(:invoice_line_item, invoice:, timesheet_entry_id: billable_entry_one_id, quantity: 240, rate: 100,
        date: period_start)
      create(:invoice_line_item, invoice:, timesheet_entry_id: billable_entry_two_id, quantity: 120, rate: 20,
        date: period_start + 1.day)
    end

    it "returns team productivity summary and per-member metrics" do
      expect_owner_state!
      result = described_class.new(company:, from: period_start, to: period_end).process

      expect(result[:summary]).to include(
        team_size: 2,
        total_hours: 8.0,
        billable_hours: 6.0,
        non_billable_hours: 2.0,
        invoiced_revenue: 440.0,
        average_hourly_rate: 73.33,
        utilization_rate: 7.5,
        billable_ratio: 75.0
      )

      first_member = result[:members].find { |member| member[:user_id] == first_user.id }
      second_member = result[:members].find { |member| member[:user_id] == second_user.id }

      expect(first_member).to include(
        total_hours: 8.0,
        billable_hours: 6.0,
        non_billable_hours: 2.0,
        invoiced_revenue: 440.0,
        average_hourly_rate: 73.33,
        utilization_rate: 15.0,
        billable_ratio: 75.0
      )
      expect(second_member).to include(
        total_hours: 0.0,
        billable_hours: 0.0,
        non_billable_hours: 0.0,
        invoiced_revenue: 0.0,
        average_hourly_rate: 0.0,
        utilization_rate: 0.0,
        billable_ratio: 0.0
      )
    end

    it "supports filtering to selected users" do
      expect_owner_state!
      result = described_class.new(company:, from: period_start, to: period_end, user_ids: [first_user.id]).process

      expect(result[:summary][:team_size]).to eq(1)
      expect(result[:members].pluck(:user_id)).to eq([first_user.id])
    end

    it "excludes users whose only company role is client" do
      client_portal_user = create(:user, current_workspace: company)
      create(:employment, company:, user: client_portal_user, joined_at: Date.new(2026, 1, 1), resigned_at: nil)
      client_portal_user.add_role(:client, company)

      expect_owner_state!
      result = described_class.new(company:, from: period_start, to: period_end).process

      expect(result[:members].pluck(:user_id)).not_to include(client_portal_user.id)
      expect(result[:summary]).to include(
        team_size: 2,
        utilization_rate: 7.5
      )
    end
  end

  describe "legacy hourly durations" do
    let(:company) { create(:company, base_currency: "USD", working_days: "5", working_hours: "40") }
    let(:client) { create(:client, company:) }
    let(:project) { create(:project, client:, billable: true) }
    let(:user) { create(:user, current_workspace: company) }
    let(:period_start) { Date.new(2026, 4, 6) }
    let(:period_end) { Date.new(2026, 4, 10) }

    before do
      create(:employment, company:, user:, joined_at: Date.new(2026, 1, 1), resigned_at: nil)

      arrange_owned_entries(
        Array.new(5) do |offset|
          { company:, user:, project:, duration: 8.0, work_date: period_start + offset.days, bill_status: "unbilled" }
        end
      )
    end

    it "normalizes hourly durations before calculating utilization" do
      expect_owner_state!
      result = described_class.new(company:, from: period_start, to: period_end).process

      expect(result[:summary]).to include(
        total_hours: 40.0,
        billable_hours: 40.0,
        utilization_rate: 100.0,
        billable_ratio: 100.0
      )
    end
  end
end
