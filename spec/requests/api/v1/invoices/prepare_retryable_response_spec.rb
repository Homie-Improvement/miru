# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Invoices PrepareRetryable response", type: :request do
  it "create answers 503 with the generic prepare_retryable reason and never echoes an internal PrepareRetryable message" do
    company = create(:company, base_currency: "USD")
    client = create(:client, company:)
    admin = create(:user, current_workspace_id: company.id)
    create(:employment, company:, user: admin)
    admin.add_role :admin, company
    sign_in admin
    internal_message = "unresolved_operation:company-#{company.id}:entry-lock-key-#{SecureRandom.hex(4)}"
    allow(Timekeeping::BillingFence).to receive(:transaction)
      .and_raise(Invoices::OperationErrors::PrepareRetryable.new(internal_message))

    send_request :post, api_v1_invoices_path(invoice: attributes_for(:invoice, client:, client_id: client.id)),
      headers: auth_headers(admin)

    # "renders a retryable HTTP response (for example 503 or 409 with a safe message and the claim_lock_busy reason)"
    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers["Retry-After"]).to eq(Timekeeping::BillingFence::RETRY_AFTER_SECONDS.to_s)
    body = JSON.parse(response.body)
    expect(body["reason"]).to eq("prepare_retryable")
    expect(body["errors"]).to eq(I18n.t("errors.prepare_retryable"))
    expect(response.body).not_to include(internal_message)
    expect(response.body).not_to include("unresolved_operation")
    expect(response.body).not_to include("entry-lock-key")
  end
end

RSpec.describe "Api::V1::Invoices PrepareRetryable response", type: :request do
  it "update answers the same fixed 503 body and never echoes an internal PrepareRetryable message" do
    company = create(:company, base_currency: "USD")
    client = create(:client, company:)
    invoice = create(:invoice, company:, client:)
    admin = create(:user, current_workspace_id: company.id)
    create(:employment, company:, user: admin)
    admin.add_role :admin, company
    sign_in admin
    internal_message = "commit_undelivered:invoice-#{invoice.id}"
    allow(Timekeeping::BillingFence).to receive(:transaction)
      .and_raise(Invoices::OperationErrors::PrepareRetryable.new(internal_message))

    send_request :patch, api_v1_invoice_path(invoice.id), params: { invoice: { reference: "retry-check" } },
      headers: auth_headers(admin)

    # "renders a retryable HTTP response (for example 503 or 409 with a safe message and the claim_lock_busy reason)"
    expect(response).to have_http_status(:service_unavailable)
    body = JSON.parse(response.body)
    expect(body).to eq("errors" => I18n.t("errors.prepare_retryable"), "reason" => "prepare_retryable")
    expect(response.body).not_to include(internal_message)
    expect(response.body).not_to include("commit_undelivered")
  end
end

RSpec.describe "Api::V1::Invoices#create when the claim lock is busy", type: :request, committed_data: true do
  include PreparedReservationsSpecSupport

  around do |example|
    with_timekeeping_env(Timekeeping::EntryApiClient::BASE_URL_ENV => "http://timekeeping.test",
                         Timekeeping::UserToken::PRIVATE_KEY_ENV => timekeeping_key_pair.to_pem) { example.run }
  end

  it "a create that meets a busy claim lock answers 503 claim_lock_busy, persists nothing, settles its one abort, and leaves nothing that blocks a later attempt" do
    company = create(:company)
    admin = create(:user, current_workspace_id: company.id)
    client_row = create(:client, company:)
    create(:employment, company:, user: admin)
    admin.add_role :admin, company
    sign_in admin

    entry = prepared_spec_projected_entry(company)
    sent = create(:invoice, company:, client: client_row, status: :sent)
    create(:invoice_line_item, invoice: sent, timesheet_entry: entry, rate: 100, quantity: 60)
    # The sent invoice claims the entry through its line alone, so the claim check must read under the lock.
    InvoiceEntryHolding.where(company_id: company.id, invoice_id: sent.id).delete_all

    TimekeepingOwnership.current.update!(owner: "timekeeping", handoff_step: nil)
    fake = TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key)
    fake.generation = TimekeepingOwnership.current.generation
    fake.add_entry(company_id: company.id, user_id: entry.user_id, project_id: entry.project_id, id: entry.id)
    allow(Timekeeping::ReservationHttp).to receive(:new)
      .and_return(TimekeepingContract::FakeClient.new(timekeeping: fake, relay: nil))

    params = {
      invoice: {
        client_id: client_row.id,
        invoice_number: "INV-CLAIM-LOCK-BUSY",
        issue_date: Date.current.iso8601,
        due_date: 30.days.from_now.to_date.iso8601,
        status: "draft",
        currency: company.base_currency,
        invoice_line_items_attributes: [
          { name: "Busy", description: "busy", date: Date.current.iso8601, rate: 100, quantity: 60,
            linked_timesheet_entry_ids: [entry.id] }
        ]
      }
    }
    invoice_count_before = Invoice.count
    intent_ids_before = InvoiceOperationIntent.where(company_id: company.id).pluck(:id)
    abort_ids_before = InvoiceOperationOutboxItem.where(company_id: company.id, kind: "abort").pluck(:id)

    key = Invoices::OtherInvoiceClaimCheck.lock_key(company.id, entry.id)
    lock_sql = ->(function) { ApplicationRecord.sanitize_sql_array(["SELECT #{function}(hashtextextended(?, 0))", key]) }
    InvoiceOperationsRecord.with_connection do |other_connection|
      other_connection.select_value(lock_sql.call("pg_advisory_lock"))
      send_request :post, api_v1_invoices_path, params:, headers: auth_headers(admin)
    ensure
      other_connection.select_value(lock_sql.call("pg_advisory_unlock"))
    end

    # "A request-level spec where a busy claim lock leads to PrepareRetryable gets a controlled retryable HTTP response (not 500) carrying the claim_lock_busy reason, and rollback and abort cleanup still complete."
    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers["Retry-After"]).to eq(Timekeeping::BillingFence::RETRY_AFTER_SECONDS.to_s)
    expect(response.parsed_body["reason"]).to eq(Timekeeping::ReservationClient::CLAIM_LOCK_BUSY_REASON)
    expect(response.parsed_body["errors"]).to eq(I18n.t("errors.prepare_retryable"))

    # Rollback: nothing from the failed save persists.
    expect(Invoice.count).to eq(invoice_count_before)
    expect(Invoice.exists?(invoice_number: "INV-CLAIM-LOCK-BUSY")).to be(false)

    # Abort cleanup: the save's intent failed and exactly one abort row was written and settles.
    new_intents = InvoiceOperationIntent.where(company_id: company.id).where.not(id: intent_ids_before)
    expect(new_intents.pluck(:state)).to eq(["failed"])
    new_aborts = InvoiceOperationOutboxItem.where(company_id: company.id, kind: "abort").where.not(id: abort_ids_before)
    expect(new_aborts.count).to eq(1)
    new_aborts.each { |row| DeliverInvoiceOperationJob.perform_now(row.id) }
    expect(new_aborts.map { |row| row.reload.delivered_at }).to all(be_present)
    expect(fake.reservations_for(entry.id).none? { |row| row["state"] == "committed" }).to be(true)
    expect(fake.reservations_for(entry.id).none? { |row| row["state"] == "provisional" }).to be(true)

    # A second delivery of the settled abort adds no second effect.
    new_aborts.each { |row| DeliverInvoiceOperationJob.perform_now(row.id) }
    expect(InvoiceOperationOutboxItem.where(company_id: company.id, kind: "abort").where.not(id: abort_ids_before).count)
      .to eq(1)

    # Trying again once the lock is free is answered on its merits (the entry is on the sent invoice),
    # never blocked by leftovers of the failed attempt, and still creates no invoice.
    send_request :post, api_v1_invoices_path, params:, headers: auth_headers(admin)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.body).to include("entry is on another invoice")
    expect(Invoice.count).to eq(invoice_count_before)
  end
end

RSpec.describe "Api::V1::Invoices#create when the prepare answers retryable with an internal reason", type: :request do
  let(:tenant_create_company) { create(:company) }
  let(:tenant_create_admin) { create(:user, current_workspace_id: tenant_create_company.id) }
  let(:tenant_create_client) { create(:client, company: tenant_create_company) }
  let(:tenant_create_other_company) { create(:company) }

  before do
    create(:employment, company: tenant_create_company, user: tenant_create_admin)
    tenant_create_admin.add_role :admin, tenant_create_company
    sign_in tenant_create_admin
  end

  it "a create that raises PrepareRetryable carrying another company's ids answers 503 with only the generic reason and no foreign identifier" do
    internal_message = "unresolved_operation:company-#{tenant_create_other_company.id}:entry-987654321"
    allow(Timekeeping::BillingFence).to receive(:transaction)
      .and_raise(Invoices::OperationErrors::PrepareRetryable.new(internal_message))

    send_request :post, api_v1_invoices_path, params: {
      invoice: {
        client_id: tenant_create_client.id,
        invoice_number: "INV-TENANT-RETRY",
        issue_date: Date.current.iso8601,
        due_date: 30.days.from_now.to_date.iso8601,
        status: "draft",
        currency: tenant_create_company.base_currency
      }
    }, headers: auth_headers(tenant_create_admin)

    # "renders a retryable HTTP response (for example 503 or 409 with a safe message and the claim_lock_busy reason)"
    expect(response).to have_http_status(:service_unavailable)
    body = response.parsed_body
    expect(body["reason"]).to eq("prepare_retryable")
    expect(body["errors"]).to eq(I18n.t("errors.prepare_retryable"))
    expect(response.body).not_to include(internal_message)
    expect(response.body).not_to include("company-#{tenant_create_other_company.id}")
    expect(response.body).not_to include("987654321")
  end
end

RSpec.describe "Api::V1::Invoices#update when the prepare answers retryable with an internal reason", type: :request do
  let(:tenant_update_company) { create(:company) }
  let(:tenant_update_admin) { create(:user, current_workspace_id: tenant_update_company.id) }
  let(:tenant_update_client) { create(:client, company: tenant_update_company) }
  let(:tenant_update_other_company) { create(:company) }

  before do
    create(:employment, company: tenant_update_company, user: tenant_update_admin)
    tenant_update_admin.add_role :admin, tenant_update_company
    sign_in tenant_update_admin
  end

  it "an update that raises PrepareRetryable carrying another company's ids answers the same 503 body and leaves the invoice unchanged" do
    invoice = create(:invoice, company: tenant_update_company, client: tenant_update_client)
    original_number = invoice.invoice_number
    internal_message = "stale_generation:company-#{tenant_update_other_company.id}"
    allow(Timekeeping::BillingFence).to receive(:transaction)
      .and_raise(Invoices::OperationErrors::PrepareRetryable.new(internal_message))

    send_request :patch, api_v1_invoice_path(invoice), params: {
      invoice: { invoice_number: "INV-TENANT-RETRY-UPDATE" }
    }, headers: auth_headers(tenant_update_admin)

    # "renders a retryable HTTP response (for example 503 or 409 with a safe message and the claim_lock_busy reason)"
    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers["Retry-After"]).to eq(Timekeeping::BillingFence::RETRY_AFTER_SECONDS.to_s)
    body = response.parsed_body
    expect(body["reason"]).to eq("prepare_retryable")
    expect(body["errors"]).to eq(I18n.t("errors.prepare_retryable"))
    expect(response.body).not_to include(internal_message)
    expect(response.body).not_to include("company-#{tenant_update_other_company.id}")
    expect(invoice.reload.invoice_number).to eq(original_number)
  end
end

RSpec.describe "Api::V1::Invoices#create meeting a busy claim lock under the timekeeping owner", type: :request, committed_data: true do
  include PreparedReservationsSpecSupport

  let(:busy_lock_company) { create(:company) }
  let(:busy_lock_admin) { create(:user, current_workspace_id: busy_lock_company.id) }
  let(:busy_lock_client) { create(:client, company: busy_lock_company) }
  let(:busy_lock_fake) { TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key) }

  around do |example|
    with_timekeeping_env(Timekeeping::EntryApiClient::BASE_URL_ENV => "http://timekeeping.test",
                         Timekeeping::UserToken::PRIVATE_KEY_ENV => timekeeping_key_pair.to_pem) { example.run }
  end

  before do
    create(:employment, company: busy_lock_company, user: busy_lock_admin)
    busy_lock_admin.add_role :admin, busy_lock_company
    sign_in busy_lock_admin
  end

  it "a create that meets its own company's busy claim lock answers 503 claim_lock_busy without naming the lock key or the claiming invoice" do
    entry = prepared_spec_projected_entry(busy_lock_company)
    sent = create(:invoice, company: busy_lock_company, client: busy_lock_client, status: :sent)
    create(:invoice_line_item, invoice: sent, timesheet_entry: entry, rate: 100, quantity: 60)
    InvoiceEntryHolding.where(company_id: busy_lock_company.id, invoice_id: sent.id).delete_all

    TimekeepingOwnership.current.update!(owner: "timekeeping", handoff_step: nil)
    busy_lock_fake.generation = TimekeepingOwnership.current.generation
    allow(Timekeeping::ReservationHttp).to receive(:new)
      .and_return(TimekeepingContract::FakeClient.new(timekeeping: busy_lock_fake, relay: nil))
    busy_lock_fake.add_entry(company_id: busy_lock_company.id, user_id: entry.user_id,
                             project_id: entry.project_id, id: entry.id)

    # The lock is held for this company's own claim on the entry, the per-company path a real contending save takes.
    key = Invoices::OtherInvoiceClaimCheck.lock_key(busy_lock_company.id, entry.id)
    lock_sql = ->(function) { ApplicationRecord.sanitize_sql_array(["SELECT #{function}(hashtextextended(?, 0))", key]) }

    InvoiceOperationsRecord.with_connection do |other_connection|
      other_connection.select_value(lock_sql.call("pg_advisory_lock"))
      expect do
        send_request :post, api_v1_invoices_path, params: {
          invoice: {
            client_id: busy_lock_client.id,
            invoice_number: "INV-TENANT-BUSY-LOCK",
            issue_date: Date.current.iso8601,
            due_date: 30.days.from_now.to_date.iso8601,
            status: "draft",
            currency: busy_lock_company.base_currency,
            invoice_line_items_attributes: [
              { name: "Busy", description: "busy", date: Date.current.iso8601, rate: 100, quantity: 60,
                linked_timesheet_entry_ids: [entry.id] }
            ]
          }
        }, headers: auth_headers(busy_lock_admin)
      end.not_to change(Invoice, :count)
    ensure
      other_connection.select_value(lock_sql.call("pg_advisory_unlock"))
    end

    # "A request-level spec where a busy claim lock leads to PrepareRetryable gets a controlled retryable HTTP response (not 500) carrying the claim_lock_busy reason, and rollback and abort cleanup still complete."
    expect(response).to have_http_status(:service_unavailable)
    body = response.parsed_body
    expect(body["reason"]).to eq(Timekeeping::ReservationClient::CLAIM_LOCK_BUSY_REASON)
    expect(body["errors"]).to eq(I18n.t("errors.prepare_retryable"))
    expect(response.body).not_to include(key)
    expect(response.body).not_to include(sent.id.to_s)
    expect(response.body).not_to include(entry.id.to_s)
  end
end

RSpec.describe "Api::V1::Invoices#create when the claim lock is busy", type: :request, committed_data: true do
  include PreparedReservationsSpecSupport

  let(:busy_lock_company) { create(:company) }
  let(:busy_lock_admin) { create(:user, current_workspace_id: busy_lock_company.id) }
  let(:busy_lock_client) { create(:client, company: busy_lock_company) }
  let(:busy_lock_fake) { TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key) }

  around do |example|
    with_timekeeping_env(Timekeeping::EntryApiClient::BASE_URL_ENV => "http://timekeeping.test",
                         Timekeeping::UserToken::PRIVATE_KEY_ENV => timekeeping_key_pair.to_pem) { example.run }
  end

  before do
    create(:employment, company: busy_lock_company, user: busy_lock_admin)
    busy_lock_admin.add_role :admin, busy_lock_company
    sign_in busy_lock_admin
  end

  it "a draft create that meets a busy claim lock answers 503 with Retry-After and reason claim_lock_busy, persists no invoice, and its abort cleanup completes" do
    entry = prepared_spec_projected_entry(busy_lock_company)
    sent = create(:invoice, company: busy_lock_company, client: busy_lock_client, status: :sent)
    create(:invoice_line_item, invoice: sent, timesheet_entry: entry, rate: 100, quantity: 60)
    # The sent invoice claims the entry through its line alone, so the claim check must read under the lock.
    InvoiceEntryHolding.where(company_id: busy_lock_company.id, invoice_id: sent.id).delete_all

    TimekeepingOwnership.current.update!(owner: "timekeeping", handoff_step: nil)
    busy_lock_fake.generation = TimekeepingOwnership.current.generation
    allow(Timekeeping::ReservationHttp).to receive(:new)
      .and_return(TimekeepingContract::FakeClient.new(timekeeping: busy_lock_fake, relay: nil))
    busy_lock_fake.add_entry(company_id: busy_lock_company.id, user_id: entry.user_id,
                             project_id: entry.project_id, id: entry.id)

    key = Invoices::OtherInvoiceClaimCheck.lock_key(busy_lock_company.id, entry.id)
    lock_sql = ->(function) { ApplicationRecord.sanitize_sql_array(["SELECT #{function}(hashtextextended(?, 0))", key]) }
    invoices_before = Invoice.count

    InvoiceOperationsRecord.with_connection do |other_connection|
      other_connection.select_value(lock_sql.call("pg_advisory_lock"))
      send_request :post, api_v1_invoices_path, params: {
        invoice: {
          client_id: busy_lock_client.id,
          invoice_number: "INV-TK-CLAIM-LOCK-BUSY",
          issue_date: Date.current.iso8601,
          due_date: 30.days.from_now.to_date.iso8601,
          status: "draft",
          currency: busy_lock_company.base_currency,
          invoice_line_items_attributes: [
            { name: "Busy", description: "busy", date: Date.current.iso8601, rate: 100, quantity: 60,
              linked_timesheet_entry_ids: [entry.id] }
          ]
        }
      }, headers: auth_headers(busy_lock_admin)
    ensure
      other_connection.select_value(lock_sql.call("pg_advisory_unlock"))
    end

    # "A request-level spec where a busy claim lock leads to PrepareRetryable gets a controlled retryable HTTP response (not 500) carrying the claim_lock_busy reason, and rollback and abort cleanup still complete."
    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers["Retry-After"]).to eq(Timekeeping::BillingFence::RETRY_AFTER_SECONDS.to_s)
    body = JSON.parse(response.body)
    expect(body["reason"]).to eq(Timekeeping::ReservationClient::CLAIM_LOCK_BUSY_REASON)
    expect(body["reason"]).to eq("claim_lock_busy")
    expect(body["errors"]).to eq(I18n.t("errors.prepare_retryable"))
    expect(response.body).not_to include(key)

    # Rollback: the save left no invoice behind.
    expect(Invoice.count).to eq(invoices_before)
    expect(Invoice.where(company_id: busy_lock_company.id, invoice_number: "INV-TK-CLAIM-LOCK-BUSY")).to be_empty

    # Abort cleanup: the intent failed and exactly one abort row settles with nothing left reserved.
    expect(InvoiceOperationIntent.where(company_id: busy_lock_company.id).pluck(:state)).to eq(["failed"])
    abort_rows = InvoiceOperationOutboxItem.where(company_id: busy_lock_company.id, kind: "abort").to_a
    expect(abort_rows.size).to eq(1)
    abort_rows.each { |row| DeliverInvoiceOperationJob.perform_now(row.id) }
    expect(abort_rows.map { |row| row.reload.delivered_at }).to all(be_present)
    expect(busy_lock_fake.reservations_for(entry.id)).to eq([])
    expect(busy_lock_fake.entry_locked?(entry.id)).to be(false)
  end
end

RSpec.describe "Api::V1::Invoices#create when the prepare answer is retryable for an unlisted reason", type: :request do
  let(:unlisted_reason_company) { create(:company) }
  let(:unlisted_reason_admin) { create(:user, current_workspace_id: unlisted_reason_company.id) }
  let(:unlisted_reason_client) { create(:client, company: unlisted_reason_company) }

  before do
    create(:employment, company: unlisted_reason_company, user: unlisted_reason_admin)
    unlisted_reason_admin.add_role :admin, unlisted_reason_company
    sign_in unlisted_reason_admin
  end

  it "a PrepareRetryable with an unlisted internal reason answers 503 with the generic prepare_retryable reason and never echoes the raw message" do
    raw_message = "unresolved_operation:co-#{unlisted_reason_company.id}"
    allow(Timekeeping::BillingFence).to receive(:transaction)
      .and_raise(Invoices::OperationErrors::PrepareRetryable.new(raw_message))

    send_request :post, api_v1_invoices_path, params: {
      invoice: {
        client_id: unlisted_reason_client.id,
        invoice_number: "INV-UNLISTED-REASON",
        issue_date: Date.current.iso8601,
        due_date: 30.days.from_now.to_date.iso8601,
        status: "draft",
        currency: unlisted_reason_company.base_currency
      }
    }, headers: auth_headers(unlisted_reason_admin)

    # "renders a retryable HTTP response (for example 503 or 409 with a safe message and the claim_lock_busy reason)"
    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers["Retry-After"]).to eq(Timekeeping::BillingFence::RETRY_AFTER_SECONDS.to_s)
    body = JSON.parse(response.body)
    expect(body["reason"]).to eq("prepare_retryable")
    expect(body["errors"]).to eq(I18n.t("errors.prepare_retryable"))
    expect(response.body).not_to include(raw_message)
    expect(response.body).not_to include("unresolved_operation")
  end
end

RSpec.describe "Api::V1::Invoices#update when the prepare answer is claim_lock_busy", type: :request do
  let(:update_busy_company) { create(:company) }
  let(:update_busy_admin) { create(:user, current_workspace_id: update_busy_company.id) }
  let(:update_busy_client) { create(:client, company: update_busy_company) }

  before do
    create(:employment, company: update_busy_company, user: update_busy_admin)
    update_busy_admin.add_role :admin, update_busy_company
    sign_in update_busy_admin
  end

  it "an invoice update whose save raises PrepareRetryable claim_lock_busy answers 503 with Retry-After and reason claim_lock_busy instead of 500" do
    invoice = create(:invoice, company: update_busy_company, client: update_busy_client)
    allow(Timekeeping::BillingFence).to receive(:transaction)
      .and_raise(Invoices::OperationErrors::PrepareRetryable.new(Timekeeping::ReservationClient::CLAIM_LOCK_BUSY_REASON))

    send_request :patch, api_v1_invoice_path(invoice), params: {
      invoice: { client_id: update_busy_client.id, invoice_number: invoice.invoice_number }
    }, headers: auth_headers(update_busy_admin)

    # "No controller handler maps that error, so the user's invoice create or update fails with a 500 instead of a controlled try-again response."
    expect(response).not_to have_http_status(:internal_server_error)
    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers["Retry-After"]).to eq(Timekeeping::BillingFence::RETRY_AFTER_SECONDS.to_s)
    body = JSON.parse(response.body)
    expect(body["reason"]).to eq("claim_lock_busy")
    expect(body["errors"]).to eq(I18n.t("errors.prepare_retryable"))
  end
end

RSpec.describe "Api::V1::Invoices PrepareRetryable response", type: :request, committed_data: true do
  it "a PrepareRetryable carrying an internal reason with a company id answers 503 with the generic reason and never echoes the raw message" do
    company = create(:company)
    admin = create(:user, current_workspace_id: company.id)
    create(:employment, company:, user: admin)
    admin.add_role :admin, company
    sign_in admin
    client_row = create(:client, company:)
    raw_message = "unresolved_operation:co-#{company.id}"
    allow(Timekeeping::BillingFence).to receive(:transaction)
      .and_raise(Invoices::OperationErrors::PrepareRetryable.new(raw_message))

    expect do
      send_request :post, api_v1_invoices_path, params: {
        invoice: {
          client_id: client_row.id,
          invoice_number: "INV-PR-UNKNOWN",
          issue_date: Date.current.iso8601,
          due_date: 30.days.from_now.to_date.iso8601,
          status: "draft",
          currency: company.base_currency
        }
      }, headers: auth_headers(admin)
    end.not_to change(Invoice, :count)

    # "renders a retryable HTTP response (for example 503 or 409 with a safe message and the claim_lock_busy reason)"
    expect(response).to have_http_status(:service_unavailable)
    body = response.parsed_body
    expect(body["reason"]).to eq("prepare_retryable")
    expect(body["reason"]).not_to eq(Timekeeping::ReservationClient::CLAIM_LOCK_BUSY_REASON)
    expect(body["errors"]).to eq(I18n.t("errors.prepare_retryable"))
    expect(response.body).not_to include(raw_message)
    expect(response.body).not_to include("unresolved_operation")
  end
end

RSpec.describe "Api::V1::Invoices PrepareRetryable response", type: :request, committed_data: true do
  it "an update whose PrepareRetryable reason is stale_generation is not reported as claim_lock_busy and gets the generic retryable 503" do
    company = create(:company)
    admin = create(:user, current_workspace_id: company.id)
    create(:employment, company:, user: admin)
    admin.add_role :admin, company
    sign_in admin
    client_row = create(:client, company:)
    invoice = create(:invoice, company:, client: client_row)
    allow(Timekeeping::BillingFence).to receive(:transaction)
      .and_raise(Invoices::OperationErrors::PrepareRetryable.new("stale_generation"))

    send_request :patch, api_v1_invoice_path(invoice), params: {
      invoice: { invoice_number: "INV-PR-UPDATE" }
    }, headers: auth_headers(admin)

    # "the user's invoice create or update fails with a 500 instead of a controlled try-again response"
    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers["Retry-After"]).to eq(Timekeeping::BillingFence::RETRY_AFTER_SECONDS.to_s)
    expect(response.parsed_body["reason"]).to eq("prepare_retryable")
    expect(response.parsed_body["errors"]).to eq(I18n.t("errors.prepare_retryable"))
    expect(invoice.reload.invoice_number).not_to eq("INV-PR-UPDATE")
  end
end

RSpec.describe "Api::V1::Invoices PrepareRetryable response", type: :request, committed_data: true do
  include PreparedReservationsSpecSupport

  around do |example|
    with_timekeeping_env(Timekeeping::EntryApiClient::BASE_URL_ENV => "http://timekeeping.test",
                         Timekeeping::UserToken::PRIVATE_KEY_ENV => timekeeping_key_pair.to_pem) { example.run }
  end

  it "a create that met a busy claim lock leaves nothing behind, so the same create sent again after the lock is released gets the real refusal and not another retryable answer" do
    company = create(:company)
    admin = create(:user, current_workspace_id: company.id)
    create(:employment, company:, user: admin)
    admin.add_role :admin, company
    sign_in admin
    client_row = create(:client, company:)
    entry = prepared_spec_projected_entry(company)
    sent = create(:invoice, company:, client: client_row, status: :sent)
    create(:invoice_line_item, invoice: sent, timesheet_entry: entry, rate: 100, quantity: 60)
    InvoiceEntryHolding.where(company_id: company.id, invoice_id: sent.id).delete_all

    TimekeepingOwnership.current.update!(owner: "timekeeping", handoff_step: nil)
    fake = TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key)
    fake.generation = TimekeepingOwnership.current.generation
    fake.add_entry(company_id: company.id, user_id: entry.user_id, project_id: entry.project_id, id: entry.id)
    allow(Timekeeping::ReservationHttp).to receive(:new)
      .and_return(TimekeepingContract::FakeClient.new(timekeeping: fake, relay: nil))

    params = {
      invoice: {
        client_id: client_row.id,
        invoice_number: "INV-PR-BUSY-RETRY",
        issue_date: Date.current.iso8601,
        due_date: 30.days.from_now.to_date.iso8601,
        status: "draft",
        currency: company.base_currency,
        invoice_line_items_attributes: [
          { name: "Busy", description: "busy", date: Date.current.iso8601, rate: 100, quantity: 60,
            linked_timesheet_entry_ids: [entry.id] }
        ]
      }
    }
    key = Invoices::OtherInvoiceClaimCheck.lock_key(company.id, entry.id)
    lock_sql = ->(function) { ApplicationRecord.sanitize_sql_array(["SELECT #{function}(hashtextextended(?, 0))", key]) }
    invoices_before = Invoice.count

    InvoiceOperationsRecord.with_connection do |other_connection|
      other_connection.select_value(lock_sql.call("pg_advisory_lock"))
      send_request :post, api_v1_invoices_path, params:, headers: auth_headers(admin)
    ensure
      other_connection.select_value(lock_sql.call("pg_advisory_unlock"))
    end

    # "A request-level spec where a busy claim lock leads to PrepareRetryable gets a controlled retryable HTTP response (not 500) carrying the claim_lock_busy reason, and rollback and abort cleanup still complete."
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body["reason"]).to eq(Timekeeping::ReservationClient::CLAIM_LOCK_BUSY_REASON)
    expect(Invoice.count).to eq(invoices_before)
    InvoiceOperationOutboxItem.where(company_id: company.id, kind: "abort", delivered_at: nil)
      .find_each { |row| DeliverInvoiceOperationJob.perform_now(row.id) }
    expect(fake.reservations_for(entry.id)).to eq([])
    expect(fake.entry_locked?(entry.id)).to be(false)

    # The retry runs with the lock free, so the claim check reads the sent
    # invoice's line and refuses; a leftover pending intent would instead make
    # it answer retryable again.
    send_request :post, api_v1_invoices_path, params:, headers: auth_headers(admin)

    expect(response).to have_http_status(:unprocessable_content)
    expect(response.body).to include("entry is on another invoice")
    expect(Invoice.count).to eq(invoices_before)
    expect(fake.reservations_for(entry.id).none? { |row| row["state"] == "committed" }).to be(true)
  end
end
