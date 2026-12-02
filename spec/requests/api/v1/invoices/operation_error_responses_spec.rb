# frozen_string_literal: true

require "rails_helper"

module OperationErrorResponsesSpecSupport
  def operation_error_create_params(client, invoice_number, line_items: nil)
    invoice = {
      client_id: client.id, invoice_number:,
      issue_date: Date.current.iso8601, due_date: 30.days.from_now.to_date.iso8601,
      status: "draft", currency: client.company.base_currency
    }
    invoice[:invoice_line_items_attributes] = line_items if line_items
    { invoice: }
  end
end

RSpec.describe "Api::V1::Invoices operation error responses", type: :request do
  include OperationErrorResponsesSpecSupport

  let(:op_error_company) { create(:company) }
  let(:op_error_admin) { create(:user, current_workspace_id: op_error_company.id) }
  let(:op_error_client) { create(:client, company: op_error_company) }
  let(:op_error_other_company) { create(:company) }
  let(:op_error_other_client) { create(:client, company: op_error_other_company) }
  let(:op_error_other_invoice) { create(:invoice, company: op_error_other_company, client: op_error_other_client) }
  let(:op_error_retry_body) { { "errors" => I18n.t("errors.prepare_retryable"), "reason" => "prepare_retryable" } }
  let(:op_error_reconcile_body) do
    { "errors" => I18n.t("errors.reconciliation_required"), "reason" => "reconciliation_required" }
  end
  let(:op_error_retryable_classes) do
    [Invoices::OperationErrors::IntentNotPending, Invoices::OperationErrors::AdapterNotAvailable]
  end

  before do
    create(:employment, company: op_error_company, user: op_error_admin)
    op_error_admin.add_role :admin, op_error_company
    sign_in op_error_admin
  end

  # A message shaped like the internal state these errors can carry: another
  # company's ids, an operation id, the remote prepare state and a store name.
  def op_error_sentinel(error_class)
    "#{error_class.name}:remote_state:committed:company-#{op_error_other_company.id}:" \
      "invoice-#{op_error_other_invoice.id}:operation-#{SecureRandom.uuid}:entry-55443322:monolith_store=bogus_store"
  end

  def expect_op_error_body_leaks_nothing(error_class, sentinel)
    expect(response.body).not_to include(sentinel)
    expect(response.body).not_to include(error_class.name.demodulize)
    expect(response.body).not_to include("remote_state")
    expect(response.body).not_to include("company-#{op_error_other_company.id}")
    expect(response.body).not_to include("invoice-#{op_error_other_invoice.id}")
    expect(response.body).not_to include("operation-")
    expect(response.body).not_to include("55443322")
    expect(response.body).not_to include("bogus_store")
    expect(response.body).not_to include("intent_not_pending")
    expect(response.body).not_to include("adapter_not_available")
  end

  def expect_op_error_reconcile_answer
    # "the answer for `ReconciliationRequired` does not tell the caller to simply retry"
    expect(response).to have_http_status(:conflict)
    expect(response.headers["Retry-After"]).to be_nil
    expect(response.parsed_body).to eq(op_error_reconcile_body)
    expect(response.parsed_body).not_to eq(op_error_retry_body)
    expect(response.parsed_body["errors"]).not_to eq(I18n.t("errors.prepare_retryable"))
    expect(response.parsed_body["errors"].downcase).not_to include("try again shortly")
  end

  def expect_op_error_retry_answer(error_class)
    # "raised during an invoice create or update each get a controlled, non-500 answer"
    expect(response).to have_http_status(:service_unavailable), "#{error_class} should answer 503"
    expect(response.headers["Retry-After"]).to eq(Timekeeping::BillingFence::RETRY_AFTER_SECONDS.to_s)
    expect(response.parsed_body).to eq(op_error_retry_body)
  end

  it "has a fixed English message for the reconciliation answer" do
    expect(I18n.exists?("errors.reconciliation_required", :en)).to be(true)
  end

  it "create raising ReconciliationRequired answers 409 without retry guidance, leaks nothing and persists no invoice" do
    error_class = Invoices::OperationErrors::ReconciliationRequired
    sentinel = op_error_sentinel(error_class)
    allow(Timekeeping::BillingFence).to receive(:transaction).and_raise(error_class.new(sentinel))
    other_before = Invoice.where(company_id: op_error_other_company.id).count

    expect do
      send_request :post, api_v1_invoices_path,
        params: operation_error_create_params(op_error_client, "INV-RECONCILE-CREATE"),
        headers: auth_headers(op_error_admin)
    end.not_to change(Invoice, :count)

    expect_op_error_reconcile_answer
    expect_op_error_body_leaks_nothing(error_class, sentinel)
    expect(Invoice.where(company_id: op_error_company.id, invoice_number: "INV-RECONCILE-CREATE")).to be_empty
    expect(Invoice.where(company_id: op_error_other_company.id).count).to eq(other_before)
  end

  it "update raising ReconciliationRequired answers the same 409 each time it is repeated and keeps the invoice as it was" do
    error_class = Invoices::OperationErrors::ReconciliationRequired
    invoice = create(:invoice, company: op_error_company, client: op_error_client)
    original = invoice.reload.attributes.except("updated_at")
    sentinel = op_error_sentinel(error_class)
    allow(Timekeeping::BillingFence).to receive(:transaction).and_raise(error_class.new(sentinel))

    # A caller that ignores the answer and sends the same save again gets the same non-retry answer.
    2.times do
      send_request :patch, api_v1_invoice_path(invoice), params: { invoice: { invoice_number: "INV-RECONCILE-UPDATE" } },
        headers: auth_headers(op_error_admin)

      expect_op_error_reconcile_answer
      expect_op_error_body_leaks_nothing(error_class, sentinel)
      expect(invoice.reload.attributes.except("updated_at")).to eq(original)
    end
  end

  it "the reconciliation answer never lets an admin change another company's invoice" do
    other_number = op_error_other_invoice.invoice_number
    allow(Timekeeping::BillingFence).to receive(:transaction)
      .and_raise(Invoices::OperationErrors::ReconciliationRequired.new("reconciliation_required"))

    send_request :patch, api_v1_invoice_path(op_error_other_invoice),
      params: { invoice: { invoice_number: "INV-RECON-OTHER" } }, headers: auth_headers(op_error_admin)

    expect(response).not_to have_http_status(:conflict)
    expect(response).not_to have_http_status(:internal_server_error)
    expect(response.body).not_to include(I18n.t("errors.reconciliation_required"))
    expect(op_error_other_invoice.reload.invoice_number).to eq(other_number)
  end

  it "create raising IntentNotPending or AdapterNotAvailable answers the generic retryable 503, leaks nothing and persists no invoice" do
    # AdapterNotAvailable is raised here by a stub because real data cannot reach it: the store
    # column only allows owners that have an adapter.
    op_error_retryable_classes.each_with_index do |error_class, index|
      sentinel = op_error_sentinel(error_class)
      allow(Timekeeping::BillingFence).to receive(:transaction).and_raise(error_class.new(sentinel))
      other_before = Invoice.where(company_id: op_error_other_company.id).count

      expect do
        send_request :post, api_v1_invoices_path,
          params: operation_error_create_params(op_error_client, "INV-RETRY-OP-#{index}"),
          headers: auth_headers(op_error_admin)
      end.not_to change(Invoice, :count)

      expect_op_error_retry_answer(error_class)
      expect_op_error_body_leaks_nothing(error_class, sentinel)
      expect(Invoice.where(company_id: op_error_other_company.id).count).to eq(other_before)
    end
  end

  it "update raising IntentNotPending or AdapterNotAvailable answers the generic retryable 503 and keeps the invoice as it was" do
    invoice = create(:invoice, company: op_error_company, client: op_error_client)
    original = invoice.reload.attributes.except("updated_at")

    op_error_retryable_classes.each do |error_class|
      sentinel = op_error_sentinel(error_class)
      allow(Timekeeping::BillingFence).to receive(:transaction).and_raise(error_class.new(sentinel))

      send_request :patch, api_v1_invoice_path(invoice), params: { invoice: { invoice_number: "INV-RETRY-OP-UPDATE" } },
        headers: auth_headers(op_error_admin)

      expect_op_error_retry_answer(error_class)
      expect_op_error_body_leaks_nothing(error_class, sentinel)
      expect(invoice.reload.attributes.except("updated_at")).to eq(original)
    end
  end

  context "more tests 2", type: :request do
    it "create raising SaveFailed answers the fixed save_failed 409 without retry guidance, leaks nothing and persists no invoice" do
      error_class = Invoices::OperationErrors::SaveFailed
      sentinel = op_error_sentinel(error_class)
      allow(Timekeeping::BillingFence).to receive(:transaction).and_raise(error_class.new(sentinel))
      other_before = Invoice.where(company_id: op_error_other_company.id).count

      expect do
        send_request :post, api_v1_invoices_path,
          params: operation_error_create_params(op_error_client, "INV-SAVE-FAILED-CREATE"),
          headers: auth_headers(op_error_admin)
      end.not_to change(Invoice, :count)

      # "remote aborted plus intent failed fails the save"
      expect(response).to have_http_status(:conflict)
      expect(response.headers["Retry-After"]).to be_nil
      expect(response.parsed_body).to eq("errors" => I18n.t("errors.save_failed"), "reason" => "save_failed")
      expect(response.parsed_body["reason"]).not_to eq("reconciliation_required")
      expect_op_error_body_leaks_nothing(error_class, sentinel)
      expect(Invoice.where(company_id: op_error_company.id, invoice_number: "INV-SAVE-FAILED-CREATE")).to be_empty
      expect(Invoice.where(company_id: op_error_other_company.id).count).to eq(other_before)
    end
  end

  context "more tests 3", type: :request do
    it "the save_failed answer never lets an admin change another company's invoice" do
      other_number = op_error_other_invoice.invoice_number
      allow(Timekeeping::BillingFence).to receive(:transaction)
        .and_raise(Invoices::OperationErrors::SaveFailed.new("save_failed"))

      send_request :patch, api_v1_invoice_path(op_error_other_invoice),
        params: { invoice: { invoice_number: "INV-SAVE-FAILED-OTHER" } }, headers: auth_headers(op_error_admin)

      expect(response).not_to have_http_status(:conflict)
      expect(response).not_to have_http_status(:internal_server_error)
      expect(response.body).not_to include(I18n.t("errors.save_failed"))
      expect(op_error_other_invoice.reload.invoice_number).to eq(other_number)
    end
  end

  context "more tests 5", type: :request do
    it "create raising SaveFailed answers 409 save_failed without retry guidance, leaks nothing and persists no invoice" do
      error_class = Invoices::OperationErrors::SaveFailed
      sentinel = op_error_sentinel(error_class)
      allow(Timekeeping::BillingFence).to receive(:transaction).and_raise(error_class.new(sentinel))

      expect do
        send_request :post, api_v1_invoices_path,
          params: operation_error_create_params(op_error_client, "INV-SAVE-FAILED-CREATE"),
          headers: auth_headers(op_error_admin)
      end.not_to change(Invoice, :count)

      expect(I18n.exists?("errors.save_failed", :en)).to be(true)
      expect(response).to have_http_status(:conflict)
      expect(response.headers["Retry-After"]).to be_nil
      expect(response.parsed_body).to eq("errors" => I18n.t("errors.save_failed"), "reason" => "save_failed")
      expect_op_error_body_leaks_nothing(error_class, sentinel)
      expect(TimekeepingPrepareRefusal.where(company_id: op_error_company.id)).to be_empty
    end
  end
end

RSpec.describe "Api::V1::Invoices operation errors on the real save path", type: :request, committed_data: true do
  include OperationErrorResponsesSpecSupport
  include PreparedReservationsSpecSupport

  let(:op_real_company) { create(:company) }
  let(:op_real_admin) { create(:user, current_workspace_id: op_real_company.id) }
  let(:op_real_client) { create(:client, company: op_real_company) }
  let(:op_real_entry) { prepared_spec_projected_entry(op_real_company) }

  before do
    create(:employment, company: op_real_company, user: op_real_admin)
    op_real_admin.add_role :admin, op_real_company
    sign_in op_real_admin
  end

  # Only prepare is replaced; every other verb, abort delivery included, reaches the real adapter.
  def op_real_replace_prepare(&prepare)
    allow(Invoices::ReservationAdapters).to receive(:for).and_wrap_original do |original, *args|
      SimpleDelegator.new(original.call(*args)).tap do |wrapped|
        wrapped.define_singleton_method(:prepare) { |request| prepare.call(request) }
      end
    end
  end

  def op_real_create(invoice_number)
    line_items = [
      { name: "Entry", description: "entry", date: Date.current.iso8601, rate: 100, quantity: 60,
        linked_timesheet_entry_ids: [op_real_entry.id] }
    ]
    send_request :post, api_v1_invoices_path,
      params: operation_error_create_params(op_real_client, invoice_number, line_items:),
      headers: auth_headers(op_real_admin)
  end

  it "create whose prepare answers committed answers 409, persists no invoice, fails its intent and settles exactly one abort" do
    op_real_entry
    committed = Invoices::ReservationOutcome.new(state: "committed", conflicts: [], counts: {})
    op_real_replace_prepare { |_request| committed }
    invoices_before = Invoice.count

    op_real_create("INV-RECONCILE-REAL")

    # "the answer for `ReconciliationRequired` does not tell the caller to simply retry."
    expect(response).to have_http_status(:conflict)
    expect(response.headers["Retry-After"]).to be_nil
    expect(response.parsed_body["reason"]).to eq("reconciliation_required")
    expect(response.body).not_to include(op_real_entry.id.to_s)

    expect(Invoice.count).to eq(invoices_before)
    expect(Invoice.where(company_id: op_real_company.id, invoice_number: "INV-RECONCILE-REAL")).to be_empty
    expect(InvoiceOperationIntent.where(company_id: op_real_company.id).pluck(:state)).to eq(["failed"])
    abort_rows = InvoiceOperationOutboxItem.where(company_id: op_real_company.id, kind: "abort").to_a
    expect(abort_rows.size).to eq(1)

    abort_rows.each { |row| DeliverInvoiceOperationJob.perform_now(row.id) }
    expect(abort_rows.map { |row| row.reload.delivered_at }).to all(be_present)

    # Delivering the settled abort again adds no second abort row.
    abort_rows.each { |row| DeliverInvoiceOperationJob.perform_now(row.id) }
    expect(InvoiceOperationOutboxItem.where(company_id: op_real_company.id, kind: "abort").count).to eq(1)
  end

  it "create whose intent is failed elsewhere during prepare answers the retryable 503, persists no invoice and leaves the intent failed" do
    op_real_entry
    prepared = Invoices::ReservationOutcome.new(state: "prepared", conflicts: [], counts: {})
    # Recovery fails the pending intent on another connection while prepare runs, so the save's guarded
    # update to committed moves no row.
    op_real_replace_prepare do |request|
      committed_data_thread do
        InvoiceOperationIntent
          .where(company_id: request.company_id, operation_id: request.operation_id, state: "pending")
          .update_all(state: "failed", finished_at: Time.current)
      end.join
      prepared
    end
    invoices_before = Invoice.count

    op_real_create("INV-INTENT-REAL")

    # "raised during an invoice create or update each get a controlled, non-500 answer"
    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers["Retry-After"]).to eq(Timekeeping::BillingFence::RETRY_AFTER_SECONDS.to_s)
    expect(response.parsed_body).to eq("errors" => I18n.t("errors.prepare_retryable"), "reason" => "prepare_retryable")
    expect(response.body).not_to include(op_real_entry.id.to_s)

    expect(Invoice.count).to eq(invoices_before)
    expect(Invoice.where(company_id: op_real_company.id, invoice_number: "INV-INTENT-REAL")).to be_empty
    expect(InvoiceOperationIntent.where(company_id: op_real_company.id).pluck(:state)).to eq(["failed"])
    # The intent was failed by recovery, not by this save, so the save writes no commit row and no
    # abort row of its own.
    expect(InvoiceOperationOutboxItem.where(company_id: op_real_company.id).count).to eq(0)
    expect(InvoiceEntryHolding.where(company_id: op_real_company.id)).not_to exist
  end

  context "more tests 4", type: :request, committed_data: true do
    it "create whose prepare answers aborted while its intent is failed elsewhere answers the save_failed 409, leaks no entry id and writes nothing" do
      op_real_entry
      aborted = Invoices::ReservationOutcome.new(state: "aborted", conflicts: [], counts: {})
      op_real_replace_prepare do |request|
        committed_data_thread do
          InvoiceOperationIntent
            .where(company_id: request.company_id, invoice_id: request.invoice_id, operation_id: request.operation_id)
            .update_all(state: "failed", finished_at: Time.current)
        end.join
        aborted
      end
      invoices_before = Invoice.count

      op_real_create("INV-SAVE-FAILED-REAL")

      # "remote aborted plus intent failed fails the save"
      expect(response).to have_http_status(:conflict)
      expect(response.headers["Retry-After"]).to be_nil
      expect(response.parsed_body).to eq("errors" => I18n.t("errors.save_failed"), "reason" => "save_failed")
      expect(response.body).not_to include(op_real_entry.id.to_s)
      expect(response.body).not_to include("SaveFailed")

      expect(Invoice.count).to eq(invoices_before)
      expect(Invoice.where(company_id: op_real_company.id, invoice_number: "INV-SAVE-FAILED-REAL")).to be_empty
      expect(InvoiceOperationIntent.where(company_id: op_real_company.id).pluck(:state)).to eq(["failed"])
      expect(InvoiceOperationOutboxItem.where(company_id: op_real_company.id).count).to eq(0)
      expect(InvoiceEntryHolding.where(company_id: op_real_company.id)).not_to exist
      expect(TimekeepingPrepareRefusal.where(company_id: op_real_company.id)).not_to exist
    end
  end

  context "more tests 6", type: :request, committed_data: true do
    # "remote aborted plus intent failed fails the save"
    it "create whose prepare answers aborted after its intent was failed elsewhere answers 409 save_failed, persists no invoice and writes no outbox row" do
      op_real_entry
      aborted = Invoices::ReservationOutcome.new(state: "aborted", conflicts: [], counts: {})
      op_real_replace_prepare do |request|
        committed_data_thread do
          InvoiceOperationIntent
            .where(company_id: request.company_id, invoice_id: request.invoice_id, operation_id: request.operation_id)
            .update_all(state: "failed", finished_at: Time.current)
        end.join
        aborted
      end
      invoices_before = Invoice.count

      op_real_create("INV-SAVE-FAILED-REAL")

      expect(response).to have_http_status(:conflict)
      expect(response.headers["Retry-After"]).to be_nil
      expect(response.parsed_body).to eq("errors" => I18n.t("errors.save_failed"), "reason" => "save_failed")
      expect(response.body).not_to include(op_real_entry.id.to_s)

      expect(Invoice.count).to eq(invoices_before)
      expect(Invoice.where(company_id: op_real_company.id, invoice_number: "INV-SAVE-FAILED-REAL")).to be_empty
      expect(InvoiceOperationIntent.where(company_id: op_real_company.id).pluck(:state)).to eq(["failed"])
      expect(InvoiceOperationOutboxItem.where(company_id: op_real_company.id).count).to eq(0)
      expect(InvoiceEntryHolding.where(company_id: op_real_company.id)).not_to exist
    end
  end
end
