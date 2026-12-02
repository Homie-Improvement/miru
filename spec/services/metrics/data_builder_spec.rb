# frozen_string_literal: true

require "rails_helper"

RSpec.describe Metrics::DataBuilder do
  let(:company) { create(:company) }
  let(:client) { create(:client, company:) }
  let(:project) { create(:project, client:) }

  describe ".build" do
    # The entries are arranged in the store that owns them in the selected
    # owner state; the metric reads their projection rows. The live Timekeeping
    # app reads company, user and project rows on its own connections, so the
    # rows are committed.
    it "builds hours logged data", committed_data: true do
      user = create(:user)
      arrange_owned_entries(
        [
          { company:, user:, project:, duration: 120, work_date: Date.current, bill_status: "non_billable" },
          { company:, user:, project:, duration: 60, work_date: Date.current, bill_status: "non_billable" }
        ]
      )

      metric = build(:metric, trackable: client, metric_type: "hours_logged", period: "week", period_date: Date.current)
      expect_owner_state!
      data = described_class.build(metric)

      expect(data[:total_minutes]).to eq(180.0)
      expect(data[:entry_count]).to eq(2)
      expect(data[:unique_projects]).to eq(1)
    end

    it "builds client revenue data" do
      create(:invoice, client:, amount: 1000, status: "paid", issue_date: Date.current)
      create(:invoice, client:, amount: 500, status: "sent", issue_date: Date.current)

      metric = build(:metric, trackable: client, metric_type: "client_revenue", period: "month", period_date: Date.current)
      expect_owner_state!
      data = described_class.build(metric)

      expect(data[:total_revenue]).to eq(1500.0)
      expect(data[:total_paid]).to eq(1000.0)
      expect(data[:invoice_count]).to eq(2)
    end
  end
end
