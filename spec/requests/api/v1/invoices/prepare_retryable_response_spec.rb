# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Invoices PrepareRetryable response", type: :request do
  include PreparedReservationsSpecSupport

  let(:retry_company) { create(:company) }
  let(:retry_admin) { create(:user, current_workspace_id: retry_company.id) }
  let(:retry_client) { create(:client, company: retry_company) }
  let(:retry_other_company) { create(:company) }
  let(:retry_generic_body) { { "errors" => I18n.t("errors.prepare_retryable"), "reason" => "prepare_retryable" } }

  before do
    create(:employment, company: retry_company, user: retry_admin)
    retry_admin.add_role :admin, retry_company
    sign_in retry_admin
  end

  def prepare_retry_create_params(invoice_number, entry_ids: nil)
    invoice = {
      client_id: retry_client.id,
      invoice_number:,
      issue_date: Date.current.iso8601,
      due_date: 30.days.from_now.to_date.iso8601,
      status: "draft",
      currency: retry_company.base_currency
    }
    if entry_ids
      invoice[:invoice_line_items_attributes] = [
        { name: "Busy", description: "busy", date: Date.current.iso8601, rate: 100, quantity: 60,
          linked_timesheet_entry_ids: entry_ids }
      ]
    end
    { invoice: }
  end

  def expect_prepare_retry_headers
    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers["Retry-After"]).to eq(Timekeeping::BillingFence::RETRY_AFTER_SECONDS.to_s)
  end

  context "when the save raises PrepareRetryable with an unlisted reason" do
    it "create answers 503 with only the generic reason and never echoes the raw message or any company's ids" do
      internal_messages = [
        "unresolved_operation:company-#{retry_other_company.id}:entry-987654321",
        "unresolved_operation:co-#{retry_company.id}",
        "unresolved_operation:company-#{retry_company.id}:entry-lock-key-#{SecureRandom.hex(4)}"
      ]

      internal_messages.each_with_index do |internal_message, index|
        allow(Timekeeping::BillingFence).to receive(:transaction)
          .and_raise(Invoices::OperationErrors::PrepareRetryable.new(internal_message))

        expect do
          send_request :post, api_v1_invoices_path, params: prepare_retry_create_params("INV-PR-UNLISTED-#{index}"),
            headers: auth_headers(retry_admin)
        end.not_to change(Invoice, :count)

        # "renders a retryable HTTP response (for example 503 or 409 with a safe message and the claim_lock_busy reason)"
        expect_prepare_retry_headers
        expect(response.parsed_body).to eq(retry_generic_body)
        expect(response.parsed_body["reason"]).not_to eq(Timekeeping::ReservationClient::CLAIM_LOCK_BUSY_REASON)
        expect(response.body).not_to include(internal_message)
        expect(response.body).not_to include("unresolved_operation")
        expect(response.body).not_to include("entry-lock-key")
        expect(response.body).not_to include("company-#{retry_other_company.id}")
        expect(response.body).not_to include("987654321")
      end
    end

    it "update answers the same fixed 503 body, never echoes the raw message, and leaves the invoice unchanged" do
      invoice = create(:invoice, company: retry_company, client: retry_client)
      original_number = invoice.invoice_number
      internal_messages = [
        "commit_undelivered:invoice-#{invoice.id}",
        "stale_generation:company-#{retry_other_company.id}",
        "stale_generation"
      ]

      internal_messages.each do |internal_message|
        allow(Timekeeping::BillingFence).to receive(:transaction)
          .and_raise(Invoices::OperationErrors::PrepareRetryable.new(internal_message))

        send_request :patch, api_v1_invoice_path(invoice), params: { invoice: { invoice_number: "INV-PR-UPDATE" } },
          headers: auth_headers(retry_admin)

        # "the user's invoice create or update fails with a 500 instead of a controlled try-again response"
        expect_prepare_retry_headers
        expect(response.parsed_body).to eq(retry_generic_body)
        expect(response.body).not_to include(internal_message)
        expect(response.body).not_to include("commit_undelivered")
        expect(response.body).not_to include("company-#{retry_other_company.id}")
        expect(invoice.reload.invoice_number).to eq(original_number)
      end
    end
  end

  context "when the save raises PrepareRetryable claim_lock_busy" do
    it "update answers 503 with Retry-After and reason claim_lock_busy instead of 500" do
      invoice = create(:invoice, company: retry_company, client: retry_client)
      allow(Timekeeping::BillingFence).to receive(:transaction)
        .and_raise(Invoices::OperationErrors::PrepareRetryable.new(Timekeeping::ReservationClient::CLAIM_LOCK_BUSY_REASON))

      send_request :patch, api_v1_invoice_path(invoice), params: {
        invoice: { client_id: retry_client.id, invoice_number: invoice.invoice_number }
      }, headers: auth_headers(retry_admin)

      # "No controller handler maps that error, so the user's invoice create or update fails with a 500 instead of a controlled try-again response."
      expect(response).not_to have_http_status(:internal_server_error)
      expect_prepare_retry_headers
      expect(response.parsed_body).to eq("errors" => I18n.t("errors.prepare_retryable"), "reason" => "claim_lock_busy")
    end
  end

  context "when a create meets a busy claim lock under the timekeeping owner", committed_data: true do
    around do |example|
      with_timekeeping_env(Timekeeping::EntryApiClient::BASE_URL_ENV => "http://timekeeping.test",
                           Timekeeping::UserToken::PRIVATE_KEY_ENV => timekeeping_key_pair.to_pem) { example.run }
    end

    it "answers 503 claim_lock_busy without internal detail, persists nothing, settles its one abort, and a retry after the lock is released is answered on its merits" do
      entry = prepared_spec_projected_entry(retry_company)
      sent = create(:invoice, company: retry_company, client: retry_client, status: :sent)
      create(:invoice_line_item, invoice: sent, timesheet_entry: entry, rate: 100, quantity: 60)
      # The sent invoice claims the entry through its line alone, so the claim check must read under the lock.
      InvoiceEntryHolding.where(company_id: retry_company.id, invoice_id: sent.id).delete_all

      TimekeepingOwnership.current.update!(owner: "timekeeping", handoff_step: nil)
      fake = TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key)
      fake.generation = TimekeepingOwnership.current.generation
      fake.add_entry(company_id: retry_company.id, user_id: entry.user_id, project_id: entry.project_id, id: entry.id)
      allow(Timekeeping::ReservationHttp).to receive(:new)
        .and_return(TimekeepingContract::FakeClient.new(timekeeping: fake, relay: nil))

      params = prepare_retry_create_params("INV-CLAIM-LOCK-BUSY", entry_ids: [entry.id])
      invoices_before = Invoice.count

      # The lock is held for this company's own claim on the entry, the per-company path a real contending save takes.
      key = Invoices::OtherInvoiceClaimCheck.lock_key(retry_company.id, entry.id)
      lock_sql = ->(function) { ApplicationRecord.sanitize_sql_array(["SELECT #{function}(hashtextextended(?, 0))", key]) }
      InvoiceOperationsRecord.with_connection do |other_connection|
        other_connection.select_value(lock_sql.call("pg_advisory_lock"))
        send_request :post, api_v1_invoices_path, params:, headers: auth_headers(retry_admin)
      ensure
        other_connection.select_value(lock_sql.call("pg_advisory_unlock"))
      end

      # "A request-level spec where a busy claim lock leads to PrepareRetryable gets a controlled retryable HTTP response (not 500) carrying the claim_lock_busy reason, and rollback and abort cleanup still complete."
      expect_prepare_retry_headers
      expect(response.parsed_body["reason"]).to eq(Timekeeping::ReservationClient::CLAIM_LOCK_BUSY_REASON)
      expect(response.parsed_body["reason"]).to eq("claim_lock_busy")
      expect(response.parsed_body["errors"]).to eq(I18n.t("errors.prepare_retryable"))
      expect(response.body).not_to include(key)
      expect(response.body).not_to include(sent.id.to_s)
      expect(response.body).not_to include(entry.id.to_s)

      # Rollback: nothing from the failed save persists.
      expect(Invoice.count).to eq(invoices_before)
      expect(Invoice.where(company_id: retry_company.id, invoice_number: "INV-CLAIM-LOCK-BUSY")).to be_empty

      # Abort cleanup: the save's intent failed and exactly one abort row settles with nothing left reserved.
      expect(InvoiceOperationIntent.where(company_id: retry_company.id).pluck(:state)).to eq(["failed"])
      abort_rows = InvoiceOperationOutboxItem.where(company_id: retry_company.id, kind: "abort").to_a
      expect(abort_rows.size).to eq(1)
      abort_rows.each { |row| DeliverInvoiceOperationJob.perform_now(row.id) }
      expect(abort_rows.map { |row| row.reload.delivered_at }).to all(be_present)
      expect(fake.reservations_for(entry.id)).to eq([])
      expect(fake.entry_locked?(entry.id)).to be(false)

      # A second delivery of the settled abort adds no second effect.
      abort_rows.each { |row| DeliverInvoiceOperationJob.perform_now(row.id) }
      expect(InvoiceOperationOutboxItem.where(company_id: retry_company.id, kind: "abort").count).to eq(1)

      # The retry runs with the lock free, so the claim check reads the sent
      # invoice's line and refuses; a leftover pending intent would instead make
      # it answer retryable again.
      send_request :post, api_v1_invoices_path, params:, headers: auth_headers(retry_admin)

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include("entry is on another invoice")
      expect(Invoice.count).to eq(invoices_before)
      expect(fake.reservations_for(entry.id).none? { |row| row["state"] == "committed" }).to be(true)
    end
  end
end
