# frozen_string_literal: true

require "rails_helper"

# The entries are arranged in the store that owns them in the selected owner
# state. The live Timekeeping app reads company, user and project rows on its
# own connections, so the rows are committed.
RSpec.describe Reports::TimeEntries::Result, committed_data: true do
  let(:company) { create(:company) }
  let(:client) { create(:client, :with_logo, company:) }
  let(:project) { create(:project, client:) }

  before do
    create_list(:user, 12)
    entry_rows = User.all.map do |user|
      create(:employment, company:, user:)
      { company:, user:, project:, duration: 480.0, note: "Did that", work_date: Date.current,
        bill_status: "non_billable" }
    end
    arrange_owned_entries(entry_rows)
  end

  describe "#process" do
    context "when group_by field is not specified" do
      es_response = [{ a: 1 }, { b: 2 }]

      it "returns data with blank label" do
        expect_owner_state!
        service_response = described_class.new(es_response, nil).process

        expect(service_response).to eq([{ label: "", entries: es_response }])
      end
    end

    context "when invalid group_by field is specified" do
        es_response = [{ a: 1 }, { b: 2 }]

        it "returns data with blank label" do
          expect_owner_state!
          service_response = described_class.new(es_response, "abc").process

          expect(service_response).to eq([{ label: "", entries: es_response }])
        end
      end

    context "when group_by team_member is specified" do
      es_response = [{ user_name: "B", id: 1, user_id: 4 }.to_dot,
                     { user_name: "B", id: 2, user_id: 4 }.to_dot,
                     { user_name: "A", id: 3, user_id: 6 }.to_dot]

      it "returns data with goupes labelled by user names" do
        expect_owner_state!
        service_response = described_class.new(es_response, "team_member").process

        expect(service_response).to eq(
          [
                    { label: "A", id: 6, entries: [{ user_name: "A", id: 3, user_id: 6 }] },
                    {
                      label: "B", id: 4,
                      entries: [{ user_name: "B", id: 1, user_id: 4 }, { user_name: "B", id: 2, user_id: 4 }]
                    }
                    ])
      end
    end

    context "when group_by client is specified" do
      es_response = [{ client_name: "B", id: 1, client_id: 4 }.to_dot,
                     { client_name: "B", id: 2, client_id: 4 }.to_dot,
                     { client_name: "A", id: 3, client_id: 6 }.to_dot]

      it "returns data with goupes labelled by user names" do
        expect_owner_state!
        service_response = described_class.new(es_response, "client").process

        expect(service_response).to eq(
          [
                    { label: "A", id: 6, entries: [{ client_name: "A", id: 3, client_id: 6 }] },
                    {
                      label: "B", id: 4,
                      entries: [{ client_name: "B", id: 1, client_id: 4 }, { client_name: "B", id: 2, client_id: 4 }]
                    }
                    ])
      end
    end

    context "when group_by project is specified" do
      es_response = [{ project_name: "B", id: 1, project_id: 4 }.to_dot,
                     { project_name: "B", id: 2, project_id: 4 }.to_dot,
                     { project_name: "A", id: 3, project_id: 5 }.to_dot]

      it "returns data with goupes labelled by user names" do
        expect_owner_state!
        service_response = described_class.new(es_response, "project").process

        expect(service_response).to eq(
          [
                    { label: "A", id: 5, entries: [{ project_name: "A", id: 3, project_id: 5 }] },
                    {
                      label: "B", id: 4,
                      entries: [{ project_name: "B", id: 1, project_id: 4 },
                                { project_name: "B", id: 2, project_id: 4 }]
                    }
                    ])
      end
    end
  end
end
