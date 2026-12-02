# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Invoices#create", type: :request do
  let_it_be(:company) { create(:company, :with_logo, base_currency: "USD") }
  let_it_be(:client) { create(:client, company:) }
  let(:user) { create(:user, email: "invoice-create-admin@example.com", current_workspace_id: company.id) }

  context "when user is an admin" do
    before do
      create(:employment, company:, user:)
      user.add_role :admin, company
      sign_in user
    end

    describe "invoice creation" do
      let(:invoice) {
        attributes_for(
          :invoice,
          invoice_number: "SAI-C1-03",
          client:,
          client_id: client.id,
          invoice_line_item: {
            name: "Test",
            description: "test description",
            data: Faker::Date.in_date_period,
            rate: 12.4,
            quantity: 34.54
          }
        )
      }

      it "creates invoice successfully" do
        expect_owner_state!
        send_request :post, api_v1_invoices_path(invoice:), headers: auth_headers(user)
        expect(response).to have_http_status(:ok)
        expected_attrs =
          ["amount", "amountDue", "amountPaid", "baseCurrencyAmount", "client", "currency", "discount", "dueDate",
           "company", "id", "invoiceLineItems", "invoiceNumber", "invoiceTaxes", "issueDate",
           "outstandingAmount", "reference", "status", "stripeEnabled", "tax"]
        expect(json_response.keys.sort).to match_array(expected_attrs)
        # Verify searchable immediately without reindex
        assert_equal ["SAI-C1-03"], Invoice.search("SAI-C1-03").map(&:invoice_number)
      end

      it "returns company data needed by the editor preview" do
        company.addresses.first.update!(address_line_1: "100 Market St", city: "San Francisco", state: "CA", country: "USA", pin: "94105")
        company.update!(
          business_phone: "+14155552671",
          tax_id: "TAX-123",
          bank_name: "QA Bank",
          bank_account_number: "12345678",
          bank_routing_number: "987654321",
          bank_swift_code: "QABKUS33",
          ein: "12-3456789",
          us_taxpayer_id: "US-TIN-1234"
        )

        expect_owner_state!
        send_request :post, api_v1_invoices_path(
          invoice: {
            client_id: client.id,
            invoice_number: "INV-COMPANY-001",
            issue_date: Date.current.iso8601,
            due_date: 30.days.from_now.to_date.iso8601,
            status: "draft",
            currency: company.base_currency,
            invoice_line_items_attributes: [
              {
                name: "Discovery",
                description: "Analysis block",
                date: Date.current.iso8601,
                rate: 100,
                quantity: 120
              }
            ]
          }), headers: auth_headers(user)

        expect(response).to have_http_status(:ok)
        expect(json_response.dig("company", "name")).to eq(company.name)
        expect(json_response.dig("company", "phoneNumber")).to eq(company.business_phone)
        expect(json_response.dig("company", "taxId")).to eq(company.tax_id)
        expect(json_response.dig("company", "ein")).to eq(company.ein)
        expect(json_response.dig("company", "usTaxpayerId")).to eq(company.us_taxpayer_id)
        expect(json_response.dig("company", "logo")).to end_with(company.company_logo)
        expect(json_response.dig("company", "bankName")).to eq(company.bank_name)
        expect(json_response.dig("company", "bankAccountNumber")).to eq(company.bank_account_number)
        expect(json_response.dig("company", "bankRoutingNumber")).to eq(company.bank_routing_number)
        expect(json_response.dig("company", "bankSwiftCode")).to eq(company.bank_swift_code)
        expect(
          json_response.dig("company", "address", "addressLine1") ||
          json_response.dig("company", "address", "address_line_1")
        ).to eq(company.current_address.address_line_1)
      end

      it "accepts zero line-item rates and rejects negative rates" do
        invoice_params = lambda do |invoice_number, rate|
          {
            client_id: client.id,
            invoice_number:,
            issue_date: Date.current.iso8601,
            due_date: 30.days.from_now.to_date.iso8601,
            status: "draft",
            currency: company.base_currency,
            invoice_line_items_attributes: [
              {
                name: "Trial period",
                description: "Complimentary trial work",
                date: Date.current.iso8601,
                rate:,
                quantity: 120
              }
            ]
          }
        end

        expect_owner_state!
        send_request :post, api_v1_invoices_path(
          invoice: invoice_params.call("INV-ZERO-RATE-001", 0)
        ), headers: auth_headers(user)

        expect(response).to have_http_status(:ok)
        expect(Invoice.find_by!(invoice_number: "INV-ZERO-RATE-001").invoice_line_items.sole.rate).to eq(0)

        expect do
          send_request :post, api_v1_invoices_path(
            invoice: invoice_params.call("INV-NEGATIVE-RATE-001", -1)
          ), headers: auth_headers(user)
        end.not_to change(Invoice, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.body).to include("greater than or equal to 0")
      end

      it "calculates invoice totals from line items, discount, and tax" do
        expect_owner_state!
        send_request :post, api_v1_invoices_path(
          invoice: {
            client_id: client.id,
            invoice_number: "INV-TOTALS-001",
            issue_date: Date.current.iso8601,
            due_date: 30.days.from_now.to_date.iso8601,
            status: "draft",
            currency: company.base_currency,
            discount: 25,
            tax: 10,
            invoice_line_items_attributes: [
              {
                name: "Discovery",
                description: "Analysis block",
                date: Date.current.iso8601,
                rate: 100,
                quantity: 120
              },
              {
                name: "QA",
                description: "Validation block",
                date: Date.current.iso8601,
                rate: 90,
                quantity: 60
              }
            ]
          }), headers: auth_headers(user)

        expect(response).to have_http_status(:ok)

        invoice = Invoice.find_by!(invoice_number: "INV-TOTALS-001")
        expect(invoice.amount.to_f).to eq(275.0)
        expect(invoice.amount_due.to_f).to eq(275.0)
        expect(json_response["amount"].to_f).to eq(275.0)
        expect(json_response["amountDue"].to_f).to eq(275.0)
      end

      it "calculates invoice totals from configured invoice taxes" do
        cgst = create(:tax_configuration, company:, name: "CGST", calculation_method: "percentage", value: 9)
        sgst = create(:tax_configuration, company:, name: "SGST", calculation_method: "percentage", value: 9)

        expect_owner_state!
        send_request :post, api_v1_invoices_path(
          invoice: {
            client_id: client.id,
            invoice_number: "INV-MULTI-TAX-001",
            issue_date: Date.current.iso8601,
            due_date: 30.days.from_now.to_date.iso8601,
            status: "draft",
            currency: company.base_currency,
            invoice_taxes_attributes: [
              { tax_configuration_id: cgst.id },
              { tax_configuration_id: sgst.id }
            ],
            invoice_line_items_attributes: [
              {
                name: "Implementation",
                description: "Taxable work",
                date: Date.current.iso8601,
                rate: 100,
                quantity: 600
              }
            ]
          }), headers: auth_headers(user)

        expect(response).to have_http_status(:ok)

        invoice = Invoice.find_by!(invoice_number: "INV-MULTI-TAX-001")
        expect(invoice.tax.to_f).to eq(180.0)
        expect(invoice.amount.to_f).to eq(1180.0)
        expect(invoice.invoice_taxes.pluck(:name, :amount)).to match_array([
          ["CGST", 90.to_d],
          ["SGST", 90.to_d]
        ])
        expect(json_response.fetch("invoiceTaxes").pluck("name")).to match_array(["CGST", "SGST"])
      end

      it "creates an invoice in the client currency and returns it in the response" do
        client.update!(currency: "EUR")
        allow(CurrencyConversionService).to receive(:get_exchange_rate)
          .with("EUR", company.base_currency, kind_of(Date))
          .and_return(1.2)

        expect_owner_state!
        send_request :post, api_v1_invoices_path(
          invoice: {
            client_id: client.id,
            invoice_number: "INV-EUR-001",
            issue_date: Date.current.iso8601,
            due_date: 30.days.from_now.to_date.iso8601,
            status: "draft",
            currency: "EUR",
            invoice_line_items_attributes: [
              {
                name: "EUR strategy block",
                description: "Euro invoice",
                date: Date.current.iso8601,
                rate: 150,
                quantity: 120
              }
            ]
          }), headers: auth_headers(user)

        expect(response).to have_http_status(:ok)

        invoice = Invoice.find_by!(invoice_number: "INV-EUR-001")
        expect(invoice.currency).to eq("EUR")
        expect(invoice.amount.to_f).to eq(300.0)
        expect(invoice.base_currency_amount.to_f).to eq(360.0)
        expect(json_response["currency"]).to eq("EUR")
        expect(json_response["baseCurrencyAmount"].to_f).to eq(360.0)
        expect(json_response.dig("client", "currency")).to eq("EUR")
      end

      it "does not create invoices for clients from another workspace" do
        other_company = create(:company)
        other_client = create(:client, company: other_company)

        expect_owner_state!
        expect do
          send_request :post, api_v1_invoices_path(
            invoice: {
              client_id: other_client.id,
              invoice_number: "INV-CROSS-WORKSPACE-001",
              issue_date: Date.current.iso8601,
              due_date: 30.days.from_now.to_date.iso8601,
              status: "draft",
              currency: company.base_currency,
              invoice_line_items_attributes: [
                {
                  name: "Cross workspace attempt",
                  description: "Should not persist",
                  date: Date.current.iso8601,
                  rate: 100,
                  quantity: 60
                }
              ]
            }), headers: auth_headers(user)
        end.not_to change(Invoice, :count)

        expect(response).to have_http_status(:not_found)
      end

      it "supports USD, EUR, and INR invoices within the same company" do
        eur_client = create(:client, company:, currency: "EUR", name: "Euro Client")
        inr_client = create(:client, company:, currency: "INR", name: "India Client")

        allow(CurrencyConversionService).to receive(:get_exchange_rate)
          .with("EUR", company.base_currency, kind_of(Date))
          .and_return(1.2)
        allow(CurrencyConversionService).to receive(:get_exchange_rate)
          .with("INR", company.base_currency, kind_of(Date))
          .and_return(0.012)

        [
          [client, "INV-USD-001", "USD", 300.0],
          [eur_client, "INV-EUR-002", "EUR", 360.0],
          [inr_client, "INV-INR-001", "INR", 3.6]
        ].each do |invoice_client, invoice_number, currency_code, expected_base_amount|
          expect_owner_state!
          send_request :post, api_v1_invoices_path(
            invoice: {
              client_id: invoice_client.id,
              invoice_number: invoice_number,
              issue_date: Date.current.iso8601,
              due_date: 30.days.from_now.to_date.iso8601,
              status: "draft",
              currency: currency_code,
              invoice_line_items_attributes: [
                {
                  name: "#{currency_code} strategy block",
                  description: "#{currency_code} invoice",
                  date: Date.current.iso8601,
                  rate: 150,
                  quantity: 120
                }
              ]
            }), headers: auth_headers(user)

          expect(response).to have_http_status(:ok)

          created_invoice = Invoice.find_by!(invoice_number:)
          expect(created_invoice.company_id).to eq(company.id)
          expect(created_invoice.currency).to eq(currency_code)
          expect(created_invoice.base_currency_amount.to_f).to eq(expected_base_amount)
        end

        expect(
          Invoice.where(invoice_number: ["INV-USD-001", "INV-EUR-002", "INV-INR-001"]).order(:invoice_number).pluck(:currency)
        ).to eq(["EUR", "INR", "USD"])
      end

      context "when client doesn't exist" do
        it "throws 404" do
          expect_owner_state!
          send_request :post, api_v1_invoices_path(
            invoice: {
              client_id: 100000,
              invoice_number: "INV0001",
              reference: "bar",
              issue_date: "2022-01-01",
              due_date: "2022-01-31"
            }), headers: auth_headers(user)
          expect(response).to have_http_status(:not_found)
        end
      end
    end
  end

  context "when user is an employee" do
    before do
      create(:employment, company:, user:)
      user.add_role :employee, company
      sign_in user
    end

    it "is not be permitted to generate an invoice" do
      expect_owner_state!
      send_request :post, api_v1_invoices_path(
        invoice: attributes_for(
          :invoice,
          client:,
          client_id: client.id,
          invoice_line_item: {
            name: "Test",
            description: "test description",
            data: Faker::Date.in_date_period,
            rate: 12.4,
            quantity: 34.54
          }
        )
      ), headers: auth_headers(user)

      expect(response).to have_http_status(:forbidden)
    end
  end

  context "when user is a book keeper" do
    before do
      create(:employment, company:, user:)
      user.add_role :book_keeper, company
      sign_in user
    end

    it "is not be permitted to generate an invoice" do
      expect_owner_state!
      send_request :post, api_v1_invoices_path(
        invoice: attributes_for(
          :invoice,
          client:,
          client_id: client.id,
          invoice_line_item: {
            name: "Test",
            description: "test description",
            data: Faker::Date.in_date_period,
            rate: 12.4,
            quantity: 34.54
          }
        )
      ), headers: auth_headers(user)

      expect(response).to have_http_status(:forbidden)
    end
  end

  context "when unauthenticated" do
    it "is not be permitted to generate an invoice" do
      expect_owner_state!
      send_request :post, api_v1_invoices_path(
        invoice: attributes_for(
          :invoice,
          client:,
          client_id: client.id
        )
      )
      expect(response).to have_http_status(:unauthorized)
      expect(json_response["error"]).to eq(I18n.t("devise.failure.unauthenticated"))
    end
  end
end

# Generated by Descant: acceptance tests.
RSpec.describe "Api::V1::Invoices#create of a sent invoice keeps its entries unlocked", type: :request,
  committed_data: true do
  let(:sent_create_company) { create(:company, base_currency: "USD") }
  let(:sent_create_client) { create(:client, company: sent_create_company) }
  let(:sent_create_admin) { create(:user, current_workspace_id: sent_create_company.id) }
  let(:sent_create_project) { create(:project, client: sent_create_client, billable: true) }

  before do
    create(:employment, company: sent_create_company, user: sent_create_admin)
    sent_create_admin.add_role :admin, sent_create_company
    sign_in sent_create_admin
  end

  # Saving a sent invoice keeps today's lock behaviour: only draft saves lock their entries,
  # so the seeded legacy "unlocked links" stay as they are.
  it "creating a sent invoice with direct and grouped entries leaves them unlocked and writes no intent" do
    row = { company: sent_create_company, user: sent_create_admin, project: sent_create_project,
            bill_status: "unbilled", locked: false, work_date: Date.current, duration: 60 }
    direct_entry_id, grouped_entry_id = arrange_owned_entries([row, row])

    expect_owner_state!
    expect do
      send_request :post, api_v1_invoices_path, params: {
        invoice: {
          client_id: sent_create_client.id,
          invoice_number: "INV-SENT-NOLOCK-001",
          issue_date: Date.current.iso8601,
          due_date: 30.days.from_now.to_date.iso8601,
          status: "sent",
          currency: sent_create_company.base_currency,
          invoice_line_items_attributes: [
            { name: "Direct", description: "d", date: Date.current.iso8601, rate: 100, quantity: 60,
              timesheet_entry_id: direct_entry_id },
            { name: "Grouped", description: "g", date: Date.current.iso8601, rate: 100, quantity: 60,
              linked_timesheet_entry_ids: [grouped_entry_id] }
          ]
        }
      }, headers: auth_headers(sent_create_admin)
    end.not_to change(InvoiceOperationIntent, :count)

    expect(response).to have_http_status(:ok)
    expect([direct_entry_id, grouped_entry_id].map { |id| owned_entry(id)["locked"] }).to eq([false, false])
  end
end

RSpec.describe "Api::V1::Invoices#create over an unlocked sent invoice's entry", type: :request,
  committed_data: true do
  let(:unlocked_link_company) { create(:company, base_currency: "USD") }
  let(:unlocked_link_client) { create(:client, company: unlocked_link_company) }
  let(:unlocked_link_admin) { create(:user, current_workspace_id: unlocked_link_company.id) }
  let(:unlocked_link_project) { create(:project, client: unlocked_link_client, billable: true) }

  before do
    create(:employment, company: unlocked_link_company, user: unlocked_link_admin)
    unlocked_link_admin.add_role :admin, unlocked_link_company
    sign_in unlocked_link_admin
  end

  # "a second kept invoice on the same entry fails with \"entry is on another invoice\""
  # The sent invoice never locked its entries and has no holding: its lines alone must block a second invoice.
  it "creating a draft with an entry on an unlocked sent invoice with no holding is refused" do
    row = { company: unlocked_link_company, user: unlocked_link_admin, project: unlocked_link_project,
            bill_status: "unbilled", locked: false, work_date: Date.current, duration: 60 }
    direct_entry_id, grouped_entry_id = arrange_owned_entries([row, row])
    sent = create(:invoice, company: unlocked_link_company, client: unlocked_link_client, status: :sent)
    create(:invoice_line_item, invoice: sent, timesheet_entry_id: direct_entry_id, rate: 100, quantity: 60)
    aggregate = create(:invoice_line_item, invoice: sent, timesheet_entry: nil, rate: 100, quantity: 60)
    create(:invoice_line_item_time_entry, invoice_line_item: aggregate, timesheet_entry_id: grouped_entry_id)
    InvoiceEntryHolding.where(company_id: unlocked_link_company.id, invoice_id: sent.id).delete_all
    expect([direct_entry_id, grouped_entry_id].map { |id| owned_entry(id)["locked"] }).to eq([false, false])

    [direct_entry_id, grouped_entry_id].each_with_index do |entry_id, index|
      expect_owner_state!
      expect do
        send_request :post, api_v1_invoices_path, params: {
          invoice: {
            client_id: unlocked_link_client.id,
            invoice_number: "INV-UNLOCKED-LINK-#{index}",
            issue_date: Date.current.iso8601,
            due_date: 30.days.from_now.to_date.iso8601,
            status: "draft",
            currency: unlocked_link_company.base_currency,
            invoice_line_items_attributes: [
              { name: "Dup", description: "dup", date: Date.current.iso8601, rate: 100, quantity: 60,
                linked_timesheet_entry_ids: [entry_id] }
            ]
          }
        }, headers: auth_headers(unlocked_link_admin)
      end.not_to change(Invoice, :count)

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include("entry is on another invoice")
      expect(owned_entry(entry_id)["locked"]).to be(false)
    end
  end
end

RSpec.describe "Api::V1::Invoices#create with nested entry lines", type: :request, committed_data: true do
  let(:nested_once_company) { create(:company, base_currency: "USD") }
  let(:nested_once_client) { create(:client, company: nested_once_company) }
  let(:nested_once_admin) { create(:user, current_workspace_id: nested_once_company.id) }
  let(:nested_once_project) { create(:project, client: nested_once_client, billable: true) }

  before do
    create(:employment, company: nested_once_company, user: nested_once_admin)
    nested_once_admin.add_role :admin, nested_once_company
    sign_in nested_once_admin
  end

  # "Nested `invoice_line_items_attributes` on create or update produce exactly one operation per request."
  it "a nested draft create with two entry lines writes exactly one intent and locks both entries" do
    row = { company: nested_once_company, user: nested_once_admin, project: nested_once_project,
            bill_status: "unbilled", locked: false, work_date: Date.current, duration: 60 }
    entry_ids = arrange_owned_entries([row, row])
    first_entry_id, second_entry_id = entry_ids
    expect(entry_ids.map { |id| owned_entry(id)["locked"] }).to eq([false, false])

    expect_owner_state!
    expect do
      send_request :post, api_v1_invoices_path, params: {
        invoice: {
          client_id: nested_once_client.id,
          invoice_number: "INV-NESTED-ONCE-001",
          issue_date: Date.current.iso8601,
          due_date: 30.days.from_now.to_date.iso8601,
          status: "draft",
          currency: nested_once_company.base_currency,
          invoice_line_items_attributes: [
            { name: "One", description: "1", date: Date.current.iso8601, rate: 100, quantity: 60,
              timesheet_entry_id: first_entry_id },
            { name: "Two", description: "2", date: Date.current.iso8601, rate: 100, quantity: 60,
              linked_timesheet_entry_ids: [second_entry_id] }
          ]
        }
      }, headers: auth_headers(nested_once_admin)
    end.to change(InvoiceOperationIntent, :count).by(1)

    expect(response).to have_http_status(:ok)
    invoice = Invoice.find_by!(invoice_number: "INV-NESTED-ONCE-001")
    expect(InvoiceOperationIntent.where(invoice_id: invoice.id).count).to eq(1)
    expect(entry_ids.map { |id| owned_entry(id)["locked"] }).to eq([true, true])
  end
end

RSpec.describe "Api::V1::Invoices#create of a sent invoice over a kept draft's entry", type: :request,
  committed_data: true do
  let(:sent_conflict_company) { create(:company, base_currency: "USD") }
  let(:sent_conflict_client) { create(:client, company: sent_conflict_company) }
  let(:sent_conflict_admin) { create(:user, current_workspace_id: sent_conflict_company.id) }
  let(:sent_conflict_project) { create(:project, client: sent_conflict_client, billable: true) }

  before do
    create(:employment, company: sent_conflict_company, user: sent_conflict_admin)
    sent_conflict_admin.add_role :admin, sent_conflict_company
    sign_in sent_conflict_admin
  end

  # "a second kept invoice on the same entry fails with \"entry is on another invoice\""
  # Scenario: the caller picks status "sent", which changes no locks, to slip an entry past the conflict check.
  it "refuses a sent invoice created over the API with an entry already on a kept draft and writes nothing" do
    entry_id, = arrange_owned_entries([
      { company: sent_conflict_company, user: sent_conflict_admin, project: sent_conflict_project,
        bill_status: "unbilled", locked: false, work_date: Date.current, duration: 60 }
    ])
    draft = create(:invoice, company: sent_conflict_company, client: sent_conflict_client)
    create(:invoice_line_item, invoice: draft, timesheet_entry_id: entry_id, rate: 100, quantity: 60)
    expect(owned_entry(entry_id)["locked"]).to be(true)
    intents_before = InvoiceOperationIntent.where(company_id: sent_conflict_company.id).count

    expect_owner_state!
    expect do
      send_request :post, api_v1_invoices_path(
        invoice: {
          client_id: sent_conflict_client.id,
          invoice_number: "INV-SENT-CONFLICT-001",
          issue_date: Date.current.iso8601,
          due_date: 30.days.from_now.to_date.iso8601,
          status: "sent",
          currency: sent_conflict_company.base_currency,
          invoice_line_items_attributes: [
            { name: "Work", description: "Work", date: Date.current.iso8601, rate: 100, quantity: 60,
              timesheet_entry_id: entry_id }
          ]
        }), headers: auth_headers(sent_conflict_admin)
    end.not_to change(Invoice, :count)

    expect(response).to have_http_status(:unprocessable_content)
    expect(response.body).to include("entry is on another invoice")
    expect(response.body).not_to include(draft.invoice_number)
    expect(response.body).not_to include("\"#{draft.id}\"")
    expect(Invoice.exists?(invoice_number: "INV-SENT-CONFLICT-001")).to be(false)
    expect(owned_entry(entry_id)["locked"]).to be(true)
    expect(draft.reload.invoice_line_items.pluck(:timesheet_entry_id)).to eq([entry_id])
    expect(InvoiceOperationIntent.where(company_id: sent_conflict_company.id).count).to eq(intents_before)
  end
end

RSpec.describe "Api::V1::Invoices#create refused over a kept invoice's entry", type: :request, committed_data: true do
  let(:abort_replay_company) { create(:company, base_currency: "USD") }
  let(:abort_replay_client) { create(:client, company: abort_replay_company) }
  let(:abort_replay_admin) { create(:user, current_workspace_id: abort_replay_company.id) }
  let(:abort_replay_project) { create(:project, client: abort_replay_client, billable: true) }

  before do
    create(:employment, company: abort_replay_company, user: abort_replay_admin)
    abort_replay_admin.add_role :admin, abort_replay_company
    sign_in abort_replay_admin
  end

  # "an API create with an entry on a kept invoice leaves a failed intent with one abort row"
  # "Commit applies the removals and is idempotent by operation_id; abort after a rollback finds nothing to undo."
  # Scenario: the abort row is delivered inline, then again by the worker and the recovery sweep.
  # None of those deliveries may unlock the entry the kept invoice still holds.
  it "keeps the other invoice's entry locked when the abort of a refused create is delivered again" do
    entry_id, = arrange_owned_entries([
      { company: abort_replay_company, user: abort_replay_admin, project: abort_replay_project,
        bill_status: "unbilled", locked: false, work_date: Date.current, duration: 60 }
    ])
    kept = create(:invoice, company: abort_replay_company, client: abort_replay_client)
    create(:invoice_line_item, invoice: kept, timesheet_entry_id: entry_id, rate: 100, quantity: 60)
    holding_before = InvoiceEntryHolding.find_by(company_id: abort_replay_company.id, invoice_id: kept.id).attributes
    expect(owned_entry(entry_id)["locked"]).to be(true)

    expect_owner_state!
    send_request :post, api_v1_invoices_path(
      invoice: {
        client_id: abort_replay_client.id,
        invoice_number: "INV-ABORT-REPLAY-001",
        issue_date: Date.current.iso8601,
        due_date: 30.days.from_now.to_date.iso8601,
        status: "draft",
        currency: abort_replay_company.base_currency,
        invoice_line_items_attributes: [
          { name: "Work", description: "Work", date: Date.current.iso8601, rate: 100, quantity: 60,
            linked_timesheet_entry_ids: [entry_id] }
        ]
      }), headers: auth_headers(abort_replay_admin)

    expect(response).to have_http_status(:unprocessable_content)
    failed = InvoiceOperationIntent.where(company_id: abort_replay_company.id, state: "failed")
    expect(failed.count).to eq(1)
    abort_rows = InvoiceOperationOutboxItem.where(company_id: abort_replay_company.id,
      operation_id: failed.first.operation_id, kind: "abort")
    expect(abort_rows.count).to eq(1)

    request = Invoices::ReservationRequest.new(
      company_id: abort_replay_company.id, invoice_id: failed.first.invoice_id,
      operation_id: failed.first.operation_id, generation: failed.first.generation,
      disposition: failed.first.disposition, entries: failed.first.desired_entry_ids
    )
    2.times { Invoices::LegacyReservations.new.abort(request) }
    DeliverInvoiceOperationJob.perform_now(abort_rows.first.id)
    RecoverInvoiceOperationIntentsJob.perform_now

    expect(owned_entry(entry_id)["locked"]).to be(true)
    expect(InvoiceEntryHolding.find_by(company_id: abort_replay_company.id, invoice_id: kept.id).attributes)
      .to eq(holding_before)
    expect(abort_rows.count).to eq(1)
  end
end

# The admin examples that send time entries. The live Timekeeping app reads
# company and project rows on its own database connections, so these rows must
# be committed, which the let_it_be rows of the first group never are.
RSpec.describe "Api::V1::Invoices#create with committed time entries", type: :request, committed_data: true do
  let(:company) { create(:company, :with_logo, base_currency: "USD") }
  let(:client) { create(:client, company:) }
  let(:user) { create(:user, email: "invoice-create-admin@example.com", current_workspace_id: company.id) }

  context "when user is an admin" do
    before do
      create(:employment, company:, user:)
      user.add_role :admin, company
      sign_in user
    end

    describe "invoice creation" do
      it "creates aggregate invoice line items linked to multiple timesheet entries" do
        project = create(:project, client:, name: "Platform Build", billable: true)
        row = { company:, user:, project:, bill_status: "unbilled", locked: false, work_date: Date.current,
                duration: 480.0, note: "Did that" }
        entry_ids = arrange_owned_entries([row, row])

        expect_owner_state!
        send_request :post, api_v1_invoices_path(
          invoice: {
            client_id: client.id,
            invoice_number: "INV-AGGREGATE-001",
            issue_date: Date.current.iso8601,
            due_date: 30.days.from_now.to_date.iso8601,
            status: "draft",
            currency: company.base_currency,
            invoice_line_items_attributes: [
              {
                name: project.name,
                description: "Aggregated project work",
                date: Date.current.iso8601,
                rate: 100,
                quantity: row.fetch(:duration) * entry_ids.size,
                linked_timesheet_entry_ids: entry_ids
              }
            ]
          }), headers: auth_headers(user)

        expect(response).to have_http_status(:ok)

        invoice = Invoice.find_by!(invoice_number: "INV-AGGREGATE-001")
        line_item = invoice.invoice_line_items.last

        expect(line_item.name).to eq("Platform Build")
        expect(line_item.timesheet_entry_id).to be_nil
        expect(line_item.linked_timesheet_entry_ids).to match_array(entry_ids)
        expect(entry_ids.map { |id| owned_entry(id)["locked"] }).to all(be(true))
      end

      it "rejects timesheet entries from another company" do
        other_company = create(:company)
        other_client = create(:client, company: other_company)
        other_project = create(:project, client: other_client)
        other_user = create(
          :user,
          email: "invoice-create-other-company@example.com",
          current_workspace_id: other_company.id
        )
        create(:employment, company: other_company, user: other_user)
        work_date = Date.current
        other_timesheet_entry_id, = arrange_owned_entries([
          { company: other_company, user: other_user, project: other_project, work_date:, duration: 60,
            note: "Did that", bill_status: "non_billable" }
        ])

        expect_owner_state!
        send_request :post, api_v1_invoices_path(
          invoice: {
            client_id: client.id,
            invoice_number: "INV-CROSS-WORKSPACE-001",
            issue_date: Date.current.iso8601,
            due_date: 30.days.from_now.to_date.iso8601,
            status: "draft",
            currency: company.base_currency,
            invoice_line_items_attributes: [
              {
                name: "Cross workspace entry",
                description: "Should fail",
                date: work_date.iso8601,
                rate: 100,
                quantity: 60,
                timesheet_entry_id: other_timesheet_entry_id
              }
            ]
          }), headers: auth_headers(user)

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.body).to include("not found")
      end
    end
  end
end

# The live Timekeeping app reads company and project rows on its own database
# connections, so this example's rows must be committed. The let_it_be rows of
# the first group sit in one open transaction for that whole group, which
# committed_data does not lift, so the example lives in its own group.
RSpec.describe "Api::V1::Invoices#create line items linked to an owned entry", type: :request,
  committed_data: true do
  let(:owned_entry_company) { create(:company, :with_logo, base_currency: "USD") }
  let(:owned_entry_client) { create(:client, company: owned_entry_company) }
  let(:owned_entry_admin) do
    create(:user, email: "invoice-create-admin@example.com", current_workspace_id: owned_entry_company.id)
  end

  before do
    create(:employment, company: owned_entry_company, user: owned_entry_admin)
    owned_entry_admin.add_role :admin, owned_entry_company
    sign_in owned_entry_admin
  end

  it "creates invoice line items with date and timesheet entry associations" do
    project = create(:project, client: owned_entry_client)
    work_date = Date.current
    timesheet_entry_id, = arrange_owned_entries([
      { company: owned_entry_company, user: owned_entry_admin, project:, work_date:, duration: 120,
        bill_status: "non_billable" }
    ])
    expect_owner_state!

    send_request :post, api_v1_invoices_path(
      invoice: {
        client_id: owned_entry_client.id,
        invoice_number: "INV-TIMESHEET-001",
        issue_date: Date.current.iso8601,
        due_date: 30.days.from_now.to_date.iso8601,
        status: "draft",
        currency: owned_entry_company.base_currency,
        invoice_line_items_attributes: [
          {
            name: "Timesheet entry",
            description: "Linked entry",
            date: work_date.iso8601,
            rate: 100,
            quantity: 120,
            timesheet_entry_id:
          }
        ]
      }), headers: auth_headers(owned_entry_admin)

    expect(response).to have_http_status(:ok)

    invoice = Invoice.find_by!(invoice_number: "INV-TIMESHEET-001")
    line_item = invoice.invoice_line_items.last

    expect(line_item.date).to eq(work_date)
    expect(line_item.timesheet_entry_id).to eq(timesheet_entry_id)
  end
end

# Generated by Descant: acceptance tests below.
RSpec.describe "Api::V1::Invoices#create timesheet entry company scope", type: :request, committed_data: true do
  # Missing ids, other companies' ids and entries with no company must all get the same 422 "not found",
  # so no response reveals that another company's entry exists.
  let(:scope_company) { create(:company, base_currency: "USD") }
  let(:scope_client) { create(:client, company: scope_company) }
  let(:scope_admin) { create(:user, current_workspace_id: scope_company.id) }
  let(:scope_project) { create(:project, client: scope_client, billable: true) }
  let(:other_company) { create(:company) }
  let(:other_user) { create(:user, current_workspace_id: other_company.id) }
  let(:other_project) { create(:project, client: create(:client, company: other_company), billable: true) }

  before do
    create(:employment, company: scope_company, user: scope_admin)
    scope_admin.add_role :admin, scope_company
    create(:employment, company: other_company, user: other_user)
    sign_in scope_admin
  end

  def company_scope_row(company:, user:, project:)
    { company:, user:, project:, bill_status: "unbilled", locked: false, work_date: Date.current, duration: 60,
      note: "Did that" }
  end

  let!(:scope_entry_ids) do
    arrange_owned_entries([
      company_scope_row(company: scope_company, user: scope_admin, project: scope_project),
      company_scope_row(company: other_company, user: other_user, project: other_project)
    ])
  end
  let(:own_entry_id) { scope_entry_ids.first }
  let(:foreign_entry) { owned_entry(scope_entry_ids.last) }
  let(:foreign_entry_id) { foreign_entry.fetch("id") }
  # entries.company_id is NOT NULL in Timekeeping and in the prepared store, so an entry with no
  # company can exist only as a timesheet_entries row. It is arranged in the legacy store in every
  # state, so in the timekeeping and rollback states this case does not reach the owning store.
  let!(:null_company_entry) do
    entry_id, = arrange_owned_entries(
      [company_scope_row(company: scope_company, user: scope_admin, project: scope_project)], state: "legacy"
    )
    entry = TimesheetEntry.unscoped.find(entry_id)
    # update_column skips the save callback that would refill company_id from the project.
    entry.update_column(:company_id, nil)
    entry
  end
  let(:null_company_entry_id) { null_company_entry.id }
  # Absent from the owning store and from timesheet_entries, so no state can find it.
  let(:missing_id) do
    known_ids = owned_entries(include_discarded: true).pluck("id") << TimesheetEntry.unscoped.maximum(:id).to_i
    known_ids.max + 1_000
  end

  def company_scope_locks(*entry_ids)
    entry_ids.map { |entry_id| owned_entry(entry_id)["locked"] }
  end

  # Every example compares against this seeded state. If the setup drifts, the examples fail here
  # instead of passing on two trivially equal responses.
  before do
    expect(foreign_entry["company_id"]).to eq(other_company.id)
    expect(TimesheetEntry.unscoped.find(null_company_entry_id).company_id).to be_nil
    expect(owned_entries(include_discarded: true).pluck("id")).not_to include(missing_id)
    expect(TimesheetEntry.unscoped.exists?(missing_id)).to be(false)
    expect(company_scope_locks(own_entry_id, foreign_entry_id) << owned_entry(null_company_entry_id, state: "legacy")["locked"])
      .to eq([false, false, false])
  end

  # Each argument is one line item's entry reference: { timesheet_entry_id: } or { linked_timesheet_entry_ids: }.
  def post_company_scope_invoice(*entry_refs)
    line_items = entry_refs.map do |entry_ref|
      { name: "Entry", description: "line", date: Date.current.iso8601, rate: 100, quantity: 60 }.merge(entry_ref)
    end
    send_request :post, api_v1_invoices_path, params: {
      invoice: {
        client_id: scope_client.id,
        invoice_number: "INV-COMPANY-SCOPE-001",
        issue_date: Date.current.iso8601,
        due_date: 30.days.from_now.to_date.iso8601,
        status: "draft",
        currency: scope_company.base_currency,
        invoice_line_items_attributes: line_items
      }
    }, headers: auth_headers(scope_admin)
    [response.status, response.body]
  end

  it "answers a foreign direct timesheet_entry_id exactly like a missing one and writes nothing" do
    foreign_result = nil
    expect_owner_state!
    expect do
      foreign_result = post_company_scope_invoice(timesheet_entry_id: foreign_entry_id)
    end.to not_change(Invoice, :count)
      .and not_change(InvoiceLineItem, :count)
      .and not_change(InvoiceLineItemTimeEntry, :count)
    missing_result = post_company_scope_invoice(timesheet_entry_id: missing_id)

    expect(foreign_result.first).to eq(422)
    expect(foreign_result).to eq(missing_result)
    expect(JSON.parse(foreign_result.last)["errors"]).to include("not found")
    expect(foreign_result.last).not_to include("same company")
    expect(foreign_result.last).not_to include(foreign_entry_id.to_s)
    expect(company_scope_locks(foreign_entry_id)).to eq([false])
  end

  it "answers a foreign linked id beside an own entry exactly like a missing one, without echoing either id" do
    foreign_result = nil
    missing_result = nil
    expect_owner_state!
    expect do
      foreign_result = post_company_scope_invoice(linked_timesheet_entry_ids: [own_entry_id, foreign_entry_id])
      missing_result = post_company_scope_invoice(linked_timesheet_entry_ids: [own_entry_id, missing_id])
    end.to not_change(Invoice, :count)
      .and not_change(InvoiceLineItem, :count)
      .and not_change(InvoiceLineItemTimeEntry, :count)

    expect(foreign_result.first).to eq(422)
    expect(foreign_result).to eq(missing_result)
    expect(JSON.parse(foreign_result.last)["errors"]).to include("not found")
    expect(foreign_result.last).not_to include(foreign_entry_id.to_s)
    expect(missing_result.last).not_to include(missing_id.to_s)
    expect(company_scope_locks(own_entry_id, foreign_entry_id)).to eq([false, false])
  end

  it "writes nothing when one request names a foreign direct entry and a foreign linked entry" do
    foreign_linked_entry_id, = arrange_owned_entries([
      company_scope_row(company: other_company, user: other_user, project: other_project)
    ])
    expect(company_scope_locks(foreign_linked_entry_id)).to eq([false])

    result = nil
    expect_owner_state!
    expect do
      result = post_company_scope_invoice(
        { timesheet_entry_id: foreign_entry_id },
        { linked_timesheet_entry_ids: [foreign_linked_entry_id] }
      )
    end.to not_change(Invoice, :count)
      .and not_change(InvoiceLineItem, :count)
      .and not_change(InvoiceLineItemTimeEntry, :count)

    expect(result.first).to eq(422)
    expect(JSON.parse(result.last)["errors"]).to include("not found")
    expect(company_scope_locks(foreign_entry_id, foreign_linked_entry_id)).to eq([false, false])
  end

  it "refuses the same foreign linked request identically when it is sent again" do
    results = Array.new(2) do
      result = nil
      expect_owner_state!
      expect do
        result = post_company_scope_invoice(linked_timesheet_entry_ids: [foreign_entry_id])
      end.to not_change(Invoice, :count)
        .and not_change(InvoiceLineItem, :count)
        .and not_change(InvoiceLineItemTimeEntry, :count)
      result
    end

    expect(results.uniq.size).to eq(1)
    expect(results.first.first).to eq(422)
    expect(JSON.parse(results.first.last)["errors"]).to include("not found")
    expect(results.first.last).not_to include(foreign_entry_id.to_s)
    expect(company_scope_locks(foreign_entry_id)).to eq([false])
  end

  it "answers a NULL-company entry, direct or linked, exactly like a missing id and leaves it unlocked" do
    direct_result = nil
    linked_result = nil
    expect_owner_state!
    expect do
      direct_result = post_company_scope_invoice(timesheet_entry_id: null_company_entry_id)
      linked_result = post_company_scope_invoice(linked_timesheet_entry_ids: [null_company_entry_id])
    end.to not_change(Invoice, :count)
      .and not_change(InvoiceLineItem, :count)
      .and not_change(InvoiceLineItemTimeEntry, :count)

    expect(direct_result.first).to eq(422)
    expect(direct_result).to eq(post_company_scope_invoice(timesheet_entry_id: missing_id))
    expect(linked_result.first).to eq(422)
    expect(linked_result).to eq(post_company_scope_invoice(linked_timesheet_entry_ids: [missing_id]))
    expect(JSON.parse(direct_result.last)["errors"]).to include("not found")
    expect(owned_entry(null_company_entry_id, state: "legacy")["locked"]).to be(false)
  end
end
