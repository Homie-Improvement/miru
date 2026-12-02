# frozen_string_literal: true

require "rails_helper"

# The invoice's five entries are arranged in the store that owns entries in the selected
# ownership state before its lines are built, because the factory's default line entry is a
# timesheet_entries row that only the legacy state reads. The live Timekeeping app reads the
# company, user and project rows on its own connections, so the rows are committed.
RSpec.describe "Send Invoice", type: :system, js: true, committed_data: true do
  let(:invoice) do
    invoice_client = create(:client)
    invoice_company = invoice_client.company
    entry_user = create(:user, current_workspace: invoice_company)
    project = create(:project, client: invoice_client, billable: true)
    entry_row = { company: invoice_company, user: entry_user, project:, bill_status: "unbilled" }
    entry_ids = arrange_owned_entries(Array.new(5, entry_row))
    lines = entry_ids.map { |entry_id| build(:invoice_line_item, invoice: nil, timesheet_entry_id: entry_id) }
    create(:invoice_with_invoice_line_items, company: invoice_company, client: invoice_client, invoice_line_items: lines)
  end
  let(:client) { invoice.client }
  let(:company) { invoice.company }
  let(:admin) { create(:user, current_workspace_id: company.id) }
  let(:owner) { create(:user, current_workspace_id: company.id) }
  let(:employee) { create(:user, current_workspace_id: company.id) }

  before do
    create(:employment, company:, user: admin)
    admin.add_role :admin, company

    create(:employment, company:, user: owner)
    owner.add_role :owner, company

    create(:employment, company:, user: employee)
    employee.add_role :employee, company
  end

  context "when logged-in user is Admin" do
      before do
        sign_in admin
      end

      include_examples "Send Invoice"
    end

  context "when logged-in user is Owner" do
    before do
      sign_in owner
    end

    include_examples "Send Invoice"
  end

  context "when logged-in user is Employee" do
    before do
      sign_in employee
    end

    it "is not able to see invoices option" do
      with_forgery_protection do
        expect_owner_state!
        visit "time-tracking"
        expect(page).to have_no_link("invoices")
      end
    end
  end
end
