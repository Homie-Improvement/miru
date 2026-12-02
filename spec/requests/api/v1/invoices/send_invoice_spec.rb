# frozen_string_literal: true

require "rails_helper"

# The invoice's five entries are arranged in the store that owns entries in the selected
# ownership state before its lines are built, because the factory's default line entry is a
# timesheet_entries row that only the legacy state reads. The live Timekeeping app reads the
# company, user and project rows on its own connections, so the rows are committed.
RSpec.describe "Api::V1::Invoices#send_invoice", type: :request, committed_data: true do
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
  let(:overdue_invoice) { create :invoice, status: "overdue" }
  let(:client) { invoice.client }
  let(:company) { invoice.company }
  let(:user) { create :user, current_workspace_id: company.id }

  before do
    allow(Current).to receive(:user).and_return(user)
    allow(Current).to receive(:company).and_return(company)
  end

  context "when user is signed in" do
    before do
      create(:employment, company:, user:)
    end

    let(:invoice_email) do
      { subject: "Some Subject", recipients: [client.email, "miru@example.com"], message: "You have an invoice!" }
    end

    context "when user is an admin" do
      before do
        user.add_role :admin, company
        sign_in user
      end

      it "returns a 200 response" do
        expect_owner_state!
        post send_invoice_api_v1_invoice_path(id: invoice.id), params: { invoice_email: },
          headers: auth_headers(user)

        expect(response).to have_http_status :ok
        expect(json_response["message"]).to eq("Invoice has been sent successfully")
      end

      it "reports the invoice as sent" do
        expect_owner_state!
        event = assert_event_reported("Invoices::Sent") do
          post send_invoice_api_v1_invoice_path(id: invoice.id), params: { invoice_email: }, headers: auth_headers(user)
        end

        expect(event[:payload].to_h[:data]).to include(invoice_id: invoice.id, recipients_count: 2)
      end

      it "returns unprocessable_content when recipients are empty" do
        empty_recipients = { subject: "Test", recipients: [], message: "Hello" }
        expect_owner_state!
        post send_invoice_api_v1_invoice_path(id: invoice.id),
          params: { invoice_email: empty_recipients },
          headers: auth_headers(user)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json_response["error"]).to eq("Recipients are required")
      end

      it "returns unprocessable_content when more than 5 recipients" do
        too_many = {
          subject: "Test",
          recipients: ["a@b.com", "b@b.com", "c@b.com", "d@b.com", "e@b.com", "f@b.com"],
          message: "Hello"
        }
        expect_owner_state!
        post send_invoice_api_v1_invoice_path(id: invoice.id),
          params: { invoice_email: too_many },
          headers: auth_headers(user)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json_response["error"]).to eq("Email can only be sent to 5 recipients.")
      end

      it "enqueues an email for delivery" do
        expect_owner_state!
        expect do
          post send_invoice_api_v1_invoice_path(id: invoice.id), params: { invoice_email: },
            headers: auth_headers(user)
        end.to have_enqueued_mail(InvoiceMailer, :send_invoice)
      end

      it "changes invoice status to sent when invoice is draft" do
        expect_owner_state!
        expect do
          post send_invoice_api_v1_invoice_path(id: invoice.id), params: { invoice_email: },
            headers: auth_headers(user)
        end.to have_enqueued_mail(InvoiceMailer, :send_invoice)
        expect(invoice.reload.status).to eq("sent")
      end

      it "sets sent_at and status atomically in a single update" do
        expect(invoice.sent_at).to be_nil
        expect_owner_state!
        post send_invoice_api_v1_invoice_path(id: invoice.id), params: { invoice_email: },
          headers: auth_headers(user)
        invoice.reload
        expect(invoice.status).to eq("sent")
        expect(invoice.sent_at).to be_present
      end

      it "does not overwrite sent_at if already set" do
        original_sent_at = 2.days.ago
        invoice.update!(sent_at: original_sent_at)
        expect_owner_state!
        post send_invoice_api_v1_invoice_path(id: invoice.id), params: { invoice_email: },
          headers: auth_headers(user)
        invoice.reload
        expect(invoice.sent_at).to be_within(1.second).of(original_sent_at)
      end

      it "does not change the invoice status to sent after sending" do
        overdue_invoice
        expect_owner_state!
        post send_invoice_api_v1_invoice_path(id: overdue_invoice.id), params: { invoice_email: },
          headers: auth_headers(user)
        expect(overdue_invoice.reload.status).to eq("overdue")
      end

      context "when invoice doesn't exist" do
        it "returns 404 response" do
          expect_owner_state!
          post send_invoice_api_v1_invoice_path(id: "random"), headers: auth_headers(user)

          expect(response).to have_http_status :not_found
          expect(json_response["errors"]).to include "Couldn't find Invoice"
        end
      end
    end

    context "when user authenticates with a cli session" do
      let(:cli_token) { CliSession.issue_for(user:, company:).last }

      before do
        user.add_role :admin, company
      end

      it "returns a 200 response" do
        cli_token
        expect_owner_state!
        post send_invoice_api_v1_invoice_path(id: invoice.id), params: { invoice_email: },
          headers: cli_auth_headers(cli_token)

        expect(response).to have_http_status(:ok)
        expect(json_response["message"]).to eq("Invoice has been sent successfully")
      end
    end

    context "when user is an employee" do
      before do
        user.add_role :employee, company
        sign_in user
      end

      it "returns a 403 response" do
        expect_owner_state!
        post send_invoice_api_v1_invoice_path(id: invoice.id), headers: auth_headers(user)

        expect(response).to have_http_status(:forbidden)
      end
    end

    context "when user is a book keeper" do
      before do
        user.add_role :book_keeper, company
        sign_in user
      end

      it "returns a 403 response" do
        expect_owner_state!
        post send_invoice_api_v1_invoice_path(id: invoice.id), headers: auth_headers(user)

        expect(response).to have_http_status(:forbidden)
      end
    end
  end

  context "when user is logged out" do
    it "returns a 401 response" do
      expect_owner_state!
      post send_invoice_api_v1_invoice_path(id: invoice.id)

      expect(response).to have_http_status(:unauthorized)
      expect(json_response["error"]).to eq(I18n.t("devise.failure.unauthenticated"))
    end
  end
end
