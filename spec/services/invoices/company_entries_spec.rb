# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::ReservationBoundary::CompanyEntries do
  describe ".within" do
    def company_entries_spec_entry(company)
      client = create(:client, company:)
      project = create(:project, client:, billable: true)
      user = create(:user, current_workspace_id: company.id)
      create(:timesheet_entry, user:, project:, bill_status: "unbilled")
    end

    it "drops ids no entry can have (0, negative, above bigint) and keeps 1 and the bigint maximum under prepare_response" do
      company = create(:company)
      bigint_max = (2**63) - 1

      # A malformed id must never be sent to the Timekeeping service: it would
      # answer invalid_request, which the monolith reads as a retry that can
      # never succeed. Ids that can name an entry are still sent for it to judge.
      kept = described_class.within(company.id, [bigint_max + 1, bigint_max, -5, -1, 0, 1], source: :prepare_response)

      expect(kept).to eq([1, bigint_max])
      expect(kept).to be_frozen
      expect(described_class.within(company.id, [0], source: :prepare_response)).to eq([])
      expect(described_class.within(company.id, [bigint_max + 1], source: :prepare_response)).to eq([])
    end

    it "under prepare_response keeps only the company's own entry when given id 0 and another company's entry" do
      own_company = create(:company)
      own_entry = company_entries_spec_entry(own_company)
      other_entry = company_entries_spec_entry(create(:company))

      # Another company's entry must never be sent across the reservation port for this
      # company, and id 0 names no entry at all, so neither may reach a prepare request.
      kept = described_class.within(own_company.id, [0, other_entry.id, own_entry.id], source: :prepare_response)

      expect(kept).to eq([own_entry.id])
      expect(kept).to be_frozen
    end

    it "under prepare_response returns nothing when given only an id past the bigint maximum and another company's entry" do
      other_entry = company_entries_spec_entry(create(:company))

      kept = described_class.within(create(:company).id, [2**63, other_entry.id], source: :prepare_response)

      expect(kept).to eq([])
    end

    it "keeps storable ids it does not hold yet, sorted once each, while dropping 0 under prepare_response" do
      company = create(:company)
      unheld_id = TimesheetEntry.unscoped.maximum(:id).to_i + 1_000
      larger_unheld_id = unheld_id + 1

      kept = described_class.within(company.id, [larger_unheld_id, 0, unheld_id, larger_unheld_id],
                                    source: :prepare_response)

      expect(kept).to eq([unheld_id, larger_unheld_id])
    end

    it "drops 0 and out-of-range ids under the projection source and raises for an unknown source" do
      company = create(:company)

      expect(described_class.within(company.id, [0, -1, 2**63], source: :projection)).to eq([])
      expect { described_class.within(company.id, [0], source: :unknown_source) }.to raise_error(ArgumentError)
    end
  end
end
