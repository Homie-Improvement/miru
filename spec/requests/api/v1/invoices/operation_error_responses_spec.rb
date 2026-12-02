require "rails_helper"

RSpec.describe "Api::V1::Invoices ReconciliationRequired response leaks nothing", type: :request do
  let(:recon_leak_company) { create(:company) }
  let(:recon_leak_admin) { create(:user, current_workspace_id: recon_leak_company.id) }
  let(:recon_leak_client) { create(:client, company: recon_leak_company) }
  let(:recon_leak_other_company) { create(:company) }

  before do
    create(:employment, company: recon_leak_company, user: recon_leak_admin)
    recon_leak_admin.add_role :admin, recon_leak_company
    sign_in recon_leak_admin
  end

  it "create answers ReconciliationRequired with a fixed 409 body that never echoes the raw message or another company's ids" do
    sentinel = "remote_committed:company-#{recon_leak_other_company.id}:operation-#{SecureRandom.uuid}:entry-424242"
    allow(Timekeeping::BillingFence).to receive(:transaction)
      .and_raise(Invoices::OperationErrors::ReconciliationRequired.new(sentinel))

    params = {
      invoice: {
        client_id: recon_leak_client.id,
        invoice_number: "INV-RECON-LEAK",
        issue_date: Date.current.iso8601,
        due_date: 30.days.from_now.to_date.iso8601,
        status: "draft",
        currency: recon_leak_company.base_currency
      }
    }

    expect do
      send_request :post, api_v1_invoices_path, params:, headers: auth_headers(recon_leak_admin)
    end.not_to change(Invoice, :count)

    # "raised during an invoice create or update each get a controlled, non-500 answer"
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to eq(
      "errors" => I18n.t("errors.reconciliation_required"),
      "reason" => "reconciliation_required"
    )
    expect(response.body).not_to include(sentinel)
    expect(response.body).not_to include("remote_committed")
    expect(response.body).not_to include("company-#{recon_leak_other_company.id}")
    expect(response.body).not_to include("424242")
    expect(response.body).not_to include("ReconciliationRequired")
  end
end

require "rails_helper"

RSpec.describe "Api::V1::Invoices intent and adapter error responses leak nothing", type: :request do
  let(:retry_leak_company) { create(:company) }
  let(:retry_leak_admin) { create(:user, current_workspace_id: retry_leak_company.id) }
  let(:retry_leak_client) { create(:client, company: retry_leak_company) }
  let(:retry_leak_other_company) { create(:company) }

  before do
    create(:employment, company: retry_leak_company, user: retry_leak_admin)
    retry_leak_admin.add_role :admin, retry_leak_company
    sign_in retry_leak_admin
  end

  it "update answers IntentNotPending and AdapterNotAvailable with the generic 503 body and never echoes their raw messages" do
    invoice = create(:invoice, company: retry_leak_company, client: retry_leak_client)
    original_number = invoice.invoice_number
    errors = [
      Invoices::OperationErrors::IntentNotPending.new("intent_not_pending:intent-#{SecureRandom.uuid}:company-#{retry_leak_other_company.id}"),
      Invoices::OperationErrors::AdapterNotAvailable.new("adapter_not_available:monolith_store=bogus_store:company-#{retry_leak_other_company.id}")
    ]

    errors.each do |error|
      allow(Timekeeping::BillingFence).to receive(:transaction).and_raise(error)

      send_request :patch, api_v1_invoice_path(invoice), params: { invoice: { invoice_number: "INV-RETRY-LEAK" } },
        headers: auth_headers(retry_leak_admin)

      # "raised during an invoice create or update each get a controlled, non-500 answer"
      expect(response).to have_http_status(:service_unavailable)
      expect(response.headers["Retry-After"]).to eq(Timekeeping::BillingFence::RETRY_AFTER_SECONDS.to_s)
      expect(response.parsed_body).to eq("errors" => I18n.t("errors.prepare_retryable"), "reason" => "prepare_retryable")
      expect(response.body).not_to include(error.message)
      expect(response.body).not_to include("intent_not_pending")
      expect(response.body).not_to include("adapter_not_available")
      expect(response.body).not_to include("bogus_store")
      expect(response.body).not_to include("company-#{retry_leak_other_company.id}")
      expect(invoice.reload.invoice_number).to eq(original_number)
    end
  end
end

require "rails_helper"

RSpec.describe "Api::V1::Invoices ReconciliationRequired on create", type: :request do
  let(:reconcile_create_company) { create(:company) }
  let(:reconcile_create_admin) { create(:user, current_workspace_id: reconcile_create_company.id) }
  let(:reconcile_create_client) { create(:client, company: reconcile_create_company) }

  before do
    create(:employment, company: reconcile_create_company, user: reconcile_create_admin)
    reconcile_create_admin.add_role :admin, reconcile_create_company
    sign_in reconcile_create_admin
  end

  it "create raising ReconciliationRequired answers 409 without Retry-After and persists no invoice" do
    sentinel = "reconciliation_required:operation-#{SecureRandom.uuid}"
    allow(Timekeeping::BillingFence).to receive(:transaction)
      .and_raise(Invoices::OperationErrors::ReconciliationRequired.new(sentinel))
    params = {
      invoice: {
        client_id: reconcile_create_client.id, invoice_number: "INV-RECONCILE-CREATE",
        issue_date: Date.current.iso8601, due_date: 30.days.from_now.to_date.iso8601,
        status: "draft", currency: reconcile_create_company.base_currency
      }
    }

    expect do
      send_request :post, api_v1_invoices_path, params:, headers: auth_headers(reconcile_create_admin)
    end.not_to change(Invoice, :count)

    # "the answer for `ReconciliationRequired` does not tell the caller to simply retry."
    expect(response).to have_http_status(:conflict)
    expect(response.headers["Retry-After"]).to be_nil
    expect(response.parsed_body).to eq(
      "errors" => I18n.t("errors.reconciliation_required"), "reason" => "reconciliation_required"
    )
    expect(response.parsed_body["errors"]).not_to eq(I18n.t("errors.prepare_retryable"))
    expect(response.body).not_to include(sentinel)
    expect(Invoice.where(company_id: reconcile_create_company.id, invoice_number: "INV-RECONCILE-CREATE")).to be_empty
  end
end

require "rails_helper"

RSpec.describe "Api::V1::Invoices ReconciliationRequired on update", type: :request do
  let(:reconcile_update_company) { create(:company) }
  let(:reconcile_update_admin) { create(:user, current_workspace_id: reconcile_update_company.id) }
  let(:reconcile_update_client) { create(:client, company: reconcile_update_company) }

  before do
    create(:employment, company: reconcile_update_company, user: reconcile_update_admin)
    reconcile_update_admin.add_role :admin, reconcile_update_company
    sign_in reconcile_update_admin
  end

  it "update raising ReconciliationRequired answers 409 without Retry-After and keeps the invoice as it was" do
    invoice = create(:invoice, company: reconcile_update_company, client: reconcile_update_client)
    original = invoice.reload.attributes.except("updated_at")
    sentinel = "reconciliation_required:invoice-#{invoice.id}:committed"
    allow(Timekeeping::BillingFence).to receive(:transaction)
      .and_raise(Invoices::OperationErrors::ReconciliationRequired.new(sentinel))

    send_request :patch, api_v1_invoice_path(invoice), params: { invoice: { invoice_number: "INV-RECONCILE-UPDATE" } },
      headers: auth_headers(reconcile_update_admin)

    # "the answer for `ReconciliationRequired` does not tell the caller to simply retry."
    expect(response).to have_http_status(:conflict)
    expect(response.headers["Retry-After"]).to be_nil
    expect(response.parsed_body).to eq(
      "errors" => I18n.t("errors.reconciliation_required"), "reason" => "reconciliation_required"
    )
    expect(response.body).not_to include(sentinel)
    expect(invoice.reload.attributes.except("updated_at")).to eq(original)
  end
end

require "rails_helper"

RSpec.describe "Api::V1::Invoices IntentNotPending on update", type: :request do
  let(:intent_update_company) { create(:company) }
  let(:intent_update_admin) { create(:user, current_workspace_id: intent_update_company.id) }
  let(:intent_update_client) { create(:client, company: intent_update_company) }

  before do
    create(:employment, company: intent_update_company, user: intent_update_admin)
    intent_update_admin.add_role :admin, intent_update_company
    sign_in intent_update_admin
  end

  it "update raising IntentNotPending answers the retryable 503 and keeps the invoice as it was" do
    invoice = create(:invoice, company: intent_update_company, client: intent_update_client)
    original = invoice.reload.attributes.except("updated_at")
    sentinel = "intent_not_pending:operation-#{SecureRandom.uuid}"
    allow(Timekeeping::BillingFence).to receive(:transaction)
      .and_raise(Invoices::OperationErrors::IntentNotPending.new(sentinel))

    send_request :patch, api_v1_invoice_path(invoice), params: { invoice: { invoice_number: "INV-INTENT-UPDATE" } },
      headers: auth_headers(intent_update_admin)

    # "Request specs show that `IntentNotPending`, `AdapterNotAvailable` and `ReconciliationRequired` raised during an invoice create or update each get a controlled, non-500 answer"
    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers["Retry-After"]).to eq(Timekeeping::BillingFence::RETRY_AFTER_SECONDS.to_s)
    expect(response.parsed_body).to eq("errors" => I18n.t("errors.prepare_retryable"), "reason" => "prepare_retryable")
    expect(response.body).not_to include(sentinel)
    expect(invoice.reload.attributes.except("updated_at")).to eq(original)
  end
end

require "rails_helper"

RSpec.describe "Api::V1::Invoices AdapterNotAvailable on create", type: :request do
  let(:adapter_create_company) { create(:company) }
  let(:adapter_create_admin) { create(:user, current_workspace_id: adapter_create_company.id) }
  let(:adapter_create_client) { create(:client, company: adapter_create_company) }

  before do
    create(:employment, company: adapter_create_company, user: adapter_create_admin)
    adapter_create_admin.add_role :admin, adapter_create_company
    sign_in adapter_create_admin
  end

  it "create raising AdapterNotAvailable answers the retryable 503 and persists no invoice" do
    # Real data cannot reach this error: the store column only allows owners that have an adapter.
    sentinel = "adapter_not_available:monolith_store-unlisted"
    allow(Timekeeping::BillingFence).to receive(:transaction)
      .and_raise(Invoices::OperationErrors::AdapterNotAvailable.new(sentinel))
    params = {
      invoice: {
        client_id: adapter_create_client.id, invoice_number: "INV-ADAPTER-CREATE",
        issue_date: Date.current.iso8601, due_date: 30.days.from_now.to_date.iso8601,
        status: "draft", currency: adapter_create_company.base_currency
      }
    }

    expect do
      send_request :post, api_v1_invoices_path, params:, headers: auth_headers(adapter_create_admin)
    end.not_to change(Invoice, :count)

    # "Request specs show that `IntentNotPending`, `AdapterNotAvailable` and `ReconciliationRequired` raised during an invoice create or update each get a controlled, non-500 answer"
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body).to eq("errors" => I18n.t("errors.prepare_retryable"), "reason" => "prepare_retryable")
    expect(response.body).not_to include(sentinel)
  end
end

require "rails_helper"

RSpec.describe "Api::V1::Invoices ReconciliationRequired on the real save path", type: :request, committed_data: true do
  include PreparedReservationsSpecSupport

  let(:reconcile_real_company) { create(:company) }
  let(:reconcile_real_admin) { create(:user, current_workspace_id: reconcile_real_company.id) }
  let(:reconcile_real_client) { create(:client, company: reconcile_real_company) }

  before do
    create(:employment, company: reconcile_real_company, user: reconcile_real_admin)
    reconcile_real_admin.add_role :admin, reconcile_real_company
    sign_in reconcile_real_admin
  end

  it "create whose prepare answers committed answers 409, persists no invoice, fails its intent and settles exactly one abort" do
    entry = prepared_spec_projected_entry(reconcile_real_company)
    committed = Invoices::ReservationOutcome.new(state: "committed", conflicts: [], counts: {})
    # Only prepare is replaced; every other verb, abort delivery included, reaches the real adapter.
    allow(Invoices::ReservationAdapters).to receive(:for).and_wrap_original do |original, *args|
      SimpleDelegator.new(original.call(*args)).tap do |wrapped|
        wrapped.define_singleton_method(:prepare) { |_request| committed }
      end
    end
    params = {
      invoice: {
        client_id: reconcile_real_client.id, invoice_number: "INV-RECONCILE-REAL",
        issue_date: Date.current.iso8601, due_date: 30.days.from_now.to_date.iso8601,
        status: "draft", currency: reconcile_real_company.base_currency,
        invoice_line_items_attributes: [
          { name: "Reconcile", description: "reconcile", date: Date.current.iso8601, rate: 100, quantity: 60,
            linked_timesheet_entry_ids: [entry.id] }
        ]
      }
    }
    invoices_before = Invoice.count

    send_request :post, api_v1_invoices_path, params:, headers: auth_headers(reconcile_real_admin)

    # "the answer for `ReconciliationRequired` does not tell the caller to simply retry."
    expect(response).to have_http_status(:conflict)
    expect(response.headers["Retry-After"]).to be_nil
    expect(response.parsed_body["reason"]).to eq("reconciliation_required")
    expect(response.body).not_to include(entry.id.to_s)

    expect(Invoice.count).to eq(invoices_before)
    expect(Invoice.where(company_id: reconcile_real_company.id, invoice_number: "INV-RECONCILE-REAL")).to be_empty
    expect(InvoiceOperationIntent.where(company_id: reconcile_real_company.id).pluck(:state)).to eq(["failed"])
    abort_rows = InvoiceOperationOutboxItem.where(company_id: reconcile_real_company.id, kind: "abort").to_a
    expect(abort_rows.size).to eq(1)

    # Delivering the settled abort again adds no second abort row.
    abort_rows.each { |row| DeliverInvoiceOperationJob.perform_now(row.id) }
    expect(InvoiceOperationOutboxItem.where(company_id: reconcile_real_company.id, kind: "abort").count).to eq(1)
  end
end

require "rails_helper"

RSpec.describe "Api::V1::Invoices operation error responses tenant boundary", type: :request do
  it "ReconciliationRequired on update answers 409 without another company's ids and touches no other company's invoice" do
    company = create(:company)
    admin = create(:user, current_workspace_id: company.id)
    create(:employment, company:, user: admin)
    admin.add_role :admin, company
    sign_in admin
    client = create(:client, company:)
    invoice = create(:invoice, company:, client:)

    other_company = create(:company)
    other_client = create(:client, company: other_company)
    other_invoice = create(:invoice, company: other_company, client: other_client)
    own_number = invoice.invoice_number
    other_number = other_invoice.invoice_number
    internal_message = "reconciliation_required:company-#{other_company.id}:invoice-#{other_invoice.id}:entry-55443322"

    allow(Timekeeping::BillingFence).to receive(:transaction)
      .and_raise(Invoices::OperationErrors::ReconciliationRequired.new(internal_message))

    send_request :patch, api_v1_invoice_path(invoice), params: { invoice: { invoice_number: "INV-RECON-OWN" } },
      headers: auth_headers(admin)

    # "the answer for `ReconciliationRequired` does not tell the caller to simply retry."
    expect(response).to have_http_status(:conflict)
    expect(response.headers["Retry-After"]).to be_nil
    expect(response.parsed_body).to eq(
      "errors" => I18n.t("errors.reconciliation_required"), "reason" => "reconciliation_required"
    )
    expect(response.body).not_to include(internal_message)
    expect(response.body).not_to include("company-#{other_company.id}")
    expect(response.body).not_to include("invoice-#{other_invoice.id}")
    expect(response.body).not_to include("55443322")
    expect(invoice.reload.invoice_number).to eq(own_number)

    # The same error path must not let this admin address another company's invoice.
    send_request :patch, api_v1_invoice_path(other_invoice), params: { invoice: { invoice_number: "INV-RECON-OTHER" } },
      headers: auth_headers(admin)

    expect(response).not_to have_http_status(:conflict)
    expect(response).not_to have_http_status(:internal_server_error)
    expect(response.body).not_to include(I18n.t("errors.reconciliation_required"))
    expect(other_invoice.reload.invoice_number).to eq(other_number)
  end
end

require "rails_helper"

RSpec.describe "Api::V1::Invoices operation error responses tenant boundary", type: :request do
  it "IntentNotPending and AdapterNotAvailable on create answer the fixed 503 body without another company's ids and create no invoice in either company" do
    company = create(:company)
    admin = create(:user, current_workspace_id: company.id)
    create(:employment, company:, user: admin)
    admin.add_role :admin, company
    sign_in admin
    client = create(:client, company:)
    other_company = create(:company)
    other_client = create(:client, company: other_company)
    create(:invoice, company: other_company, client: other_client)

    errors = [Invoices::OperationErrors::IntentNotPending, Invoices::OperationErrors::AdapterNotAvailable]
    errors.each_with_index do |error_class, index|
      internal_message = "#{error_class.name}:company-#{other_company.id}:client-#{other_client.id}:operation-#{SecureRandom.uuid}"
      allow(Timekeeping::BillingFence).to receive(:transaction).and_raise(error_class.new(internal_message))
      own_before = Invoice.where(company_id: company.id).count
      other_before = Invoice.where(company_id: other_company.id).count

      send_request :post, api_v1_invoices_path, params: {
        invoice: {
          client_id: client.id, invoice_number: "INV-TENANT-#{index}", issue_date: Date.current.iso8601,
          due_date: 30.days.from_now.to_date.iso8601, status: "draft", currency: company.base_currency
        }
      }, headers: auth_headers(admin)

      # "raised during an invoice create or update each get a controlled, non-500 answer"
      expect(response).to have_http_status(:service_unavailable)
      expect(response.headers["Retry-After"]).to eq(Timekeeping::BillingFence::RETRY_AFTER_SECONDS.to_s)
      expect(response.parsed_body).to eq("errors" => I18n.t("errors.prepare_retryable"), "reason" => "prepare_retryable")
      expect(response.body).not_to include(internal_message)
      expect(response.body).not_to include("company-#{other_company.id}")
      expect(response.body).not_to include("client-#{other_client.id}")
      expect(Invoice.where(company_id: company.id).count).to eq(own_before)
      expect(Invoice.where(company_id: other_company.id).count).to eq(other_before)
    end
  end
end

# frozen_string_literal: true
require "rails_helper"

RSpec.describe "Api::V1::Invoices ReconciliationRequired create response", type: :request do
  let(:reconcile_company) { create(:company) }
  let(:reconcile_admin) { create(:user, current_workspace_id: reconcile_company.id) }
  let(:reconcile_client) { create(:client, company: reconcile_company) }

  before do
    create(:employment, company: reconcile_company, user: reconcile_admin)
    reconcile_admin.add_role :admin, reconcile_company
    sign_in reconcile_admin
  end

  it "create answers ReconciliationRequired with a 409 reconciliation_required body, no Retry-After and no retry wording" do
    sentinel = "reconciliation_required:company-#{reconcile_company.id}:operation-#{SecureRandom.uuid}"
    allow(Timekeeping::BillingFence).to receive(:transaction)
      .and_raise(Invoices::OperationErrors::ReconciliationRequired.new(sentinel))
    params = {
      invoice: {
        client_id: reconcile_client.id,
        invoice_number: "INV-RECONCILE-CREATE",
        issue_date: Date.current.iso8601,
        due_date: 30.days.from_now.to_date.iso8601,
        status: "draft",
        currency: reconcile_company.base_currency
      }
    }

    expect do
      send_request :post, api_v1_invoices_path, params:, headers: auth_headers(reconcile_admin)
    end.not_to change(Invoice, :count)

    # "Request specs show that `IntentNotPending`, `AdapterNotAvailable` and `ReconciliationRequired` raised during an invoice create or update each get a controlled, non-500 answer, and that the answer for `ReconciliationRequired` does not tell the caller to simply retry."
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to eq(
      "errors" => I18n.t("errors.reconciliation_required"), "reason" => "reconciliation_required"
    )
    expect(I18n.exists?("errors.reconciliation_required", :en)).to be(true)
    expect(response.headers["Retry-After"]).to be_nil
    expect(response.parsed_body["errors"]).not_to eq(I18n.t("errors.prepare_retryable"))
    expect(response.parsed_body["errors"].downcase).not_to include("try again shortly")
    expect(response.body).not_to include(sentinel)
    expect(response.body).not_to include("operation-")
  end
end

# frozen_string_literal: true
require "rails_helper"

RSpec.describe "Api::V1::Invoices ReconciliationRequired update response", type: :request do
  let(:reconcile_update_company) { create(:company) }
  let(:reconcile_update_admin) { create(:user, current_workspace_id: reconcile_update_company.id) }
  let(:reconcile_update_client) { create(:client, company: reconcile_update_company) }

  before do
    create(:employment, company: reconcile_update_company, user: reconcile_update_admin)
    reconcile_update_admin.add_role :admin, reconcile_update_company
    sign_in reconcile_update_admin
  end

  it "update answers ReconciliationRequired with a 409 and no Retry-After and leaves the invoice unchanged" do
    invoice = create(:invoice, company: reconcile_update_company, client: reconcile_update_client)
    original_number = invoice.invoice_number
    sentinel = "reconciliation_required:invoice-#{invoice.id}:remote-committed"
    allow(Timekeeping::BillingFence).to receive(:transaction)
      .and_raise(Invoices::OperationErrors::ReconciliationRequired.new(sentinel))

    send_request :patch, api_v1_invoice_path(invoice), params: { invoice: { invoice_number: "INV-RECONCILE-UPDATE" } },
      headers: auth_headers(reconcile_update_admin)

    # "Request specs show that `IntentNotPending`, `AdapterNotAvailable` and `ReconciliationRequired` raised during an invoice create or update each get a controlled, non-500 answer, and that the answer for `ReconciliationRequired` does not tell the caller to simply retry."
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to eq(
      "errors" => I18n.t("errors.reconciliation_required"), "reason" => "reconciliation_required"
    )
    expect(response.headers["Retry-After"]).to be_nil
    expect(response.parsed_body["errors"].downcase).not_to include("try again shortly")
    expect(response.body).not_to include(sentinel)
    expect(response.body).not_to include("remote-committed")
    expect(invoice.reload.invoice_number).to eq(original_number)
  end
end

# frozen_string_literal: true
require "rails_helper"

RSpec.describe "Api::V1::Invoices retryable operation error create response", type: :request do
  let(:retry_op_company) { create(:company) }
  let(:retry_op_admin) { create(:user, current_workspace_id: retry_op_company.id) }
  let(:retry_op_client) { create(:client, company: retry_op_company) }

  before do
    create(:employment, company: retry_op_company, user: retry_op_admin)
    retry_op_admin.add_role :admin, retry_op_company
    sign_in retry_op_admin
  end

  it "create answers IntentNotPending and AdapterNotAvailable with the generic retryable 503 and never echoes the message" do
    errors = {
      Invoices::OperationErrors::IntentNotPending => "intent_not_pending:company-#{retry_op_company.id}:intent-424242",
      Invoices::OperationErrors::AdapterNotAvailable => "adapter_not_available:monolith_store-unknown"
    }

    errors.each_with_index do |(error_class, sentinel), index|
      allow(Timekeeping::BillingFence).to receive(:transaction).and_raise(error_class.new(sentinel))
      params = {
        invoice: {
          client_id: retry_op_client.id,
          invoice_number: "INV-RETRY-OP-#{index}",
          issue_date: Date.current.iso8601,
          due_date: 30.days.from_now.to_date.iso8601,
          status: "draft",
          currency: retry_op_company.base_currency
        }
      }

      expect do
        send_request :post, api_v1_invoices_path, params:, headers: auth_headers(retry_op_admin)
      end.not_to change(Invoice, :count)

      # "Request specs show that `IntentNotPending`, `AdapterNotAvailable` and `ReconciliationRequired` raised during an invoice create or update each get a controlled, non-500 answer, and that the answer for `ReconciliationRequired` does not tell the caller to simply retry."
      expect(response).to have_http_status(:service_unavailable), "#{error_class} should answer 503"
      expect(response.headers["Retry-After"]).to eq(Timekeeping::BillingFence::RETRY_AFTER_SECONDS.to_s)
      expect(response.parsed_body).to eq("errors" => I18n.t("errors.prepare_retryable"), "reason" => "prepare_retryable")
      expect(response.body).not_to include(sentinel)
      expect(response.body).not_to include("424242")
      expect(response.body).not_to include("monolith_store")
    end
  end
end

# frozen_string_literal: true
require "rails_helper"

RSpec.describe "Api::V1::Invoices retryable operation error update response", type: :request do
  let(:retry_op_update_company) { create(:company) }
  let(:retry_op_update_admin) { create(:user, current_workspace_id: retry_op_update_company.id) }
  let(:retry_op_update_client) { create(:client, company: retry_op_update_company) }

  before do
    create(:employment, company: retry_op_update_company, user: retry_op_update_admin)
    retry_op_update_admin.add_role :admin, retry_op_update_company
    sign_in retry_op_update_admin
  end

  it "update answers IntentNotPending and AdapterNotAvailable with the generic retryable 503 and leaves the invoice unchanged" do
    invoice = create(:invoice, company: retry_op_update_company, client: retry_op_update_client)
    original_number = invoice.invoice_number
    errors = {
      Invoices::OperationErrors::IntentNotPending => "intent_not_pending:invoice-#{invoice.id}",
      Invoices::OperationErrors::AdapterNotAvailable => "adapter_not_available:owner-mystery"
    }

    errors.each do |error_class, sentinel|
      allow(Timekeeping::BillingFence).to receive(:transaction).and_raise(error_class.new(sentinel))

      send_request :patch, api_v1_invoice_path(invoice), params: { invoice: { invoice_number: "INV-RETRY-OP-UPDATE" } },
        headers: auth_headers(retry_op_update_admin)

      # "Request specs show that `IntentNotPending`, `AdapterNotAvailable` and `ReconciliationRequired` raised during an invoice create or update each get a controlled, non-500 answer, and that the answer for `ReconciliationRequired` does not tell the caller to simply retry."
      expect(response).to have_http_status(:service_unavailable), "#{error_class} should answer 503"
      expect(response.headers["Retry-After"]).to eq(Timekeeping::BillingFence::RETRY_AFTER_SECONDS.to_s)
      expect(response.parsed_body).to eq("errors" => I18n.t("errors.prepare_retryable"), "reason" => "prepare_retryable")
      expect(response.body).not_to include(sentinel)
      expect(response.body).not_to include("owner-mystery")
      expect(invoice.reload.invoice_number).to eq(original_number)
    end
  end
end

require "rails_helper"

RSpec.describe "Api::V1::Invoices operation error responses", type: :request do
  let(:adv_company) { create(:company) }
  let(:adv_admin) { create(:user, current_workspace_id: adv_company.id) }
  let(:adv_client) { create(:client, company: adv_company) }
  let(:adv_other_company) { create(:company) }

  before do
    create(:employment, company: adv_company, user: adv_admin)
    adv_admin.add_role :admin, adv_company
    sign_in adv_admin
  end

  it "create never echoes another company's ids or store state carried in any of the three error messages" do
    error_classes = [
      Invoices::OperationErrors::IntentNotPending,
      Invoices::OperationErrors::AdapterNotAvailable,
      Invoices::OperationErrors::ReconciliationRequired
    ]

    error_classes.each_with_index do |error_class, index|
      sentinel = "remote_state:committed:company-#{adv_other_company.id}:operation-#{SecureRandom.uuid}:store-legacy"
      allow(Timekeeping::BillingFence).to receive(:transaction).and_raise(error_class.new(sentinel))

      params = {
        invoice: {
          client_id: adv_client.id, invoice_number: "INV-ADV-LEAK-#{index}",
          issue_date: Date.current.iso8601, due_date: 30.days.from_now.to_date.iso8601,
          status: "draft", currency: adv_company.base_currency
        }
      }

      expect do
        send_request :post, api_v1_invoices_path, params:, headers: auth_headers(adv_admin)
      end.not_to change(Invoice, :count)

      # "each get a controlled, non-500 answer"
      expect(response).not_to have_http_status(:internal_server_error), "#{error_class.name} reached Rails as a 500"
      expect(response.body).not_to include(sentinel)
      expect(response.body).not_to include("company-#{adv_other_company.id}")
      expect(response.body).not_to include("remote_state")
      expect(response.body).not_to include("store-legacy")
      expect(response.body).not_to include(error_class.name)
    end
  end
end

require "rails_helper"

RSpec.describe "Api::V1::Invoices operation error responses", type: :request do
  let(:adv_company) { create(:company) }
  let(:adv_admin) { create(:user, current_workspace_id: adv_company.id) }
  let(:adv_client) { create(:client, company: adv_company) }

  before do
    create(:employment, company: adv_company, user: adv_admin)
    adv_admin.add_role :admin, adv_company
    sign_in adv_admin
  end

  it "update repeated after a ReconciliationRequired answer is never told to retry and never changes the invoice" do
    invoice = create(:invoice, company: adv_company, client: adv_client)
    original_number = invoice.invoice_number
    allow(Timekeeping::BillingFence).to receive(:transaction)
      .and_raise(Invoices::OperationErrors::ReconciliationRequired.new("reconciliation_required"))
    retry_body = { "errors" => I18n.t("errors.prepare_retryable"), "reason" => "prepare_retryable" }

    # A caller that ignores the answer and sends the same save again must get the same non-retry answer.
    2.times do
      send_request :patch, api_v1_invoice_path(invoice), params: { invoice: { invoice_number: "INV-ADV-RECON" } },
        headers: auth_headers(adv_admin)

      # "the answer for `ReconciliationRequired` does not tell the caller to simply retry"
      expect(response).to have_http_status(:conflict)
      expect(response.headers["Retry-After"]).to be_nil
      expect(response.parsed_body).not_to eq(retry_body)
      expect(response.parsed_body["reason"]).to eq("reconciliation_required")
      expect(response.parsed_body["errors"]).to eq(I18n.t("errors.reconciliation_required"))
      expect(response.parsed_body["errors"]).not_to include("try again shortly")
      expect(invoice.reload.invoice_number).to eq(original_number)
    end
  end
end

RSpec.describe "Api::V1::Invoices IntentNotPending on the real save path", type: :request, committed_data: true do
  include PreparedReservationsSpecSupport

  let(:intent_real_company) { create(:company) }
  let(:intent_real_admin) { create(:user, current_workspace_id: intent_real_company.id) }
  let(:intent_real_client) { create(:client, company: intent_real_company) }

  before do
    create(:employment, company: intent_real_company, user: intent_real_admin)
    intent_real_admin.add_role :admin, intent_real_company
    sign_in intent_real_admin
  end

  it "create whose intent is failed elsewhere during prepare answers the retryable 503, persists no invoice and leaves the intent failed" do
    entry = prepared_spec_projected_entry(intent_real_company)
    prepared = Invoices::ReservationOutcome.new(state: "prepared", conflicts: [], counts: {})
    # Recovery fails the pending intent on another connection while prepare runs, so the save's guarded
    # update to committed moves no row. Every other verb reaches the real adapter.
    fail_intent_elsewhere = lambda do |request|
      committed_data_thread do
        InvoiceOperationIntent
          .where(company_id: request.company_id, operation_id: request.operation_id, state: "pending")
          .update_all(state: "failed", finished_at: Time.current)
      end.join
      prepared
    end
    allow(Invoices::ReservationAdapters).to receive(:for).and_wrap_original do |original, *args|
      SimpleDelegator.new(original.call(*args)).tap do |wrapped|
        wrapped.define_singleton_method(:prepare) { |request| fail_intent_elsewhere.call(request) }
      end
    end
    params = {
      invoice: {
        client_id: intent_real_client.id, invoice_number: "INV-INTENT-REAL",
        issue_date: Date.current.iso8601, due_date: 30.days.from_now.to_date.iso8601,
        status: "draft", currency: intent_real_company.base_currency,
        invoice_line_items_attributes: [
          { name: "Intent", description: "intent", date: Date.current.iso8601, rate: 100, quantity: 60,
            linked_timesheet_entry_ids: [entry.id] }
        ]
      }
    }
    invoices_before = Invoice.count

    send_request :post, api_v1_invoices_path, params:, headers: auth_headers(intent_real_admin)

    # "raised during an invoice create or update each get a controlled, non-500 answer"
    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers["Retry-After"]).to eq(Timekeeping::BillingFence::RETRY_AFTER_SECONDS.to_s)
    expect(response.parsed_body).to eq("errors" => I18n.t("errors.prepare_retryable"), "reason" => "prepare_retryable")
    expect(response.body).not_to include(entry.id.to_s)

    expect(Invoice.count).to eq(invoices_before)
    expect(Invoice.where(company_id: intent_real_company.id, invoice_number: "INV-INTENT-REAL")).to be_empty
    expect(InvoiceOperationIntent.where(company_id: intent_real_company.id).pluck(:state)).to eq(["failed"])
    # The intent was failed by recovery, not by this save, so the save writes no commit row and no
    # abort row of its own.
    expect(InvoiceOperationOutboxItem.where(company_id: intent_real_company.id).count).to eq(0)
    expect(InvoiceEntryHolding.where(company_id: intent_real_company.id)).not_to exist
  end
end
