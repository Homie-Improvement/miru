# frozen_string_literal: true

require "rails_helper"

# The entries are arranged in the store that owns them in the selected owner
# state; the report reads their projection rows. The live Timekeeping app reads
# company, user and project rows on its own connections, so the rows are committed.
RSpec.describe Reports::TimeEntries::DownloadService, committed_data: true do
  let(:company) { create(:company) }
  let(:client) { create(:client, :with_logo, company:) }
  let(:project) { create(:project, client:) }
  let(:csv_headers) do
    "Project,Client,Note,Team Member,Date,Hours Logged"
  end
  let(:report_entries) { [double("TimeEntry")] }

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
    subject { described_class.new(
      {
        group_by: "team_member",
        format: "csv"
      },
      company)
    }

    it "Fetches all the users data" do
      expect_owner_state!
      subject.process
      data = subject.reports
      all_users_with_name = User.all.map(&:full_name).sort
      expect(data.pluck(:label)).to eq(all_users_with_name)
    end

    it "generates CSV report" do
      expect_owner_state!
      data = subject.process
      expect(data).to include(csv_headers)
    end

    it "generates a PDF report using Reports::GeneratePdf" do
      params = { group_by: "team_member", from: Date.current.beginning_of_month, to: Date.current.end_of_month, format: "pdf" }
      service = described_class.new(params, company)

      pdf_generator = instance_double(Reports::GeneratePdf)
      allow(Reports::GeneratePdf).to receive(:new).with(:time_entries, anything, company).and_return(pdf_generator)
      allow(pdf_generator).to receive(:process).and_return("PDF content")

      expect_owner_state!
      result = service.process
      expect(result).to eq("PDF content")
    end
  end
end
