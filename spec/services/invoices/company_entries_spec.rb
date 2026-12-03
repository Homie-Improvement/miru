# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::ReservationBoundary::CompanyEntries do
  context "more tests 2" do
    it "within drops ids no entry can have (0, negative, above bigint) and keeps 1 and the bigint maximum under prepare_response" do
      company = create(:company)
      bigint_max = (2**63) - 1

      # A malformed id must never be sent to the Timekeeping service: it would
      # answer invalid_request, which the monolith reads as a retry that can
      # never succeed. Ids that can name an entry are still sent for it to judge.
      kept = described_class.within(company.id, [bigint_max + 1, -5, 0, 1, bigint_max], source: :prepare_response)

      expect(kept).to eq([1, bigint_max])
      expect(kept).to be_frozen
    end
  end

  context "more tests 3" do
    it "under prepare_response keeps only the company's own entry when given id 0 and another company's entry" do
      own_company = create(:company)
      own_client = create(:client, company: own_company)
      own_project = create(:project, client: own_client, billable: true)
      own_user = create(:user, current_workspace_id: own_company.id)
      own_entry = create(:timesheet_entry, user: own_user, project: own_project, bill_status: "unbilled")

      other_company = create(:company)
      other_client = create(:client, company: other_company)
      other_project = create(:project, client: other_client, billable: true)
      other_user = create(:user, current_workspace_id: other_company.id)
      other_entry = create(:timesheet_entry, user: other_user, project: other_project, bill_status: "unbilled")

      # Another company's entry must never be sent across the reservation port for this
      # company, and id 0 names no entry at all, so neither may reach a prepare request.
      kept = described_class.within(own_company.id, [0, other_entry.id, own_entry.id], source: :prepare_response)

      expect(kept).to eq([own_entry.id])
      expect(kept).to be_frozen
    end
  end

  context "more tests 4" do
    it "under prepare_response returns nothing when given only an id past the bigint maximum and another company's entry" do
      own_company = create(:company)

      other_company = create(:company)
      other_client = create(:client, company: other_company)
      other_project = create(:project, client: other_client, billable: true)
      other_user = create(:user, current_workspace_id: other_company.id)
      other_entry = create(:timesheet_entry, user: other_user, project: other_project, bill_status: "unbilled")

      kept = described_class.within(own_company.id, [2**63, other_entry.id], source: :prepare_response)

      expect(kept).to eq([])
    end
  end

  context "more tests 5" do
    it "drops 0 and negative entry ids under the prepare_response source, since no entry can have them" do
      company = create(:company)

      expect(described_class.within(company.id, [0], source: :prepare_response)).to eq([])
      expect(described_class.within(company.id, [-5, 0], source: :prepare_response)).to eq([])
    end
  end

  context "more tests 6" do
    it "drops an id above the bigint maximum under prepare_response and keeps the bigint maximum itself" do
      company = create(:company)
      bigint_max = (2**63) - 1

      expect(described_class.within(company.id, [bigint_max + 1], source: :prepare_response)).to eq([])

      # No row holds the bigint maximum, so Timekeeping's prepare answer still decides it.
      kept = described_class.within(company.id, [bigint_max, bigint_max + 1, 0], source: :prepare_response)
      expect(kept).to eq([bigint_max])
      expect(kept).to be_frozen
    end
  end

  context "more tests 7" do
    it "keeps storable ids it does not hold yet, sorted once each, while dropping 0 under prepare_response" do
      company = create(:company)
      unheld_id = TimesheetEntry.unscoped.maximum(:id).to_i + 1_000
      larger_unheld_id = unheld_id + 1

      kept = described_class.within(company.id, [larger_unheld_id, 0, unheld_id, larger_unheld_id],
                                    source: :prepare_response)

      expect(kept).to eq([unheld_id, larger_unheld_id])
    end
  end

  context "more tests 8" do
    it "drops 0 and out-of-range ids under the projection source and raises for an unknown source" do
      company = create(:company)

      expect(described_class.within(company.id, [0, -1, 2**63], source: :projection)).to eq([])
      expect { described_class.within(company.id, [0], source: :unknown_source) }.to raise_error(ArgumentError)
    end
  end
end
