# frozen_string_literal: true

require "rails_helper"

# Pins today's end state of timesheet entries after each invoice action that locks or
# unlocks them. Every example reads `locked` and `bill_status` back from the store that
# owns entries in the selected ownership state; none checks that a callback ran, because
# a later callback can undo an earlier unlock. Examples marked "deliberate fix pending:
# may change" are the only ones a later behaviour change is expected to flip.
#
# Each example arranges all its entries in one arrange_owned_entries call before it
# creates any invoice line: in the timekeeping state a later arrangement reloads the
# live store and would drop the reservations the lines made. The live Timekeeping app
# reads company, user and project rows on its own connections, so the rows are committed.
RSpec.describe "Characterization: invoice timesheet entry locking", type: :request, committed_data: true do
  let(:company) { create(:company) }
  let(:client) { create(:client, company:) }
  let(:project) { create(:project, client:, billable: true) }
  let(:entry_owner) { create(:user, current_workspace_id: company.id) }
  let(:admin) { create(:user, current_workspace_id: company.id) }

  before do
    create(:employment, company:, user: admin)
    admin.add_role :admin, company
    sign_in admin
  end

  # Ids of count unlocked, unbilled entries in the owning store. A draft's lines lock
  # them when they are created.
  def locking_spec_entries(count)
    row = { company:, user: entry_owner, project:, bill_status: "unbilled", locked: false,
            work_date: Date.current, duration: 60 }
    arrange_owned_entries(Array.new(count, row))
  end

  # A sent invoice whose entries its own lines locked while it was a draft: the state
  # sending a draft leaves (see L6), so the lock is the invoice's own reservation in every
  # owner. The block adds the lines. The status is set without callbacks, so no send runs.
  def locking_spec_sent_invoice
    invoice = create(:invoice, company:, client:)
    yield invoice
    invoice.update_column(:status, "sent")
    invoice
  end

  def locking_spec_direct_line(invoice, entry_id)
    create(:invoice_line_item, invoice:, timesheet_entry_id: entry_id, rate: 100, quantity: 60)
  end

  # A project aggregate line has no direct entry; its entries are linked through join rows.
  def locking_spec_aggregate_line(invoice, linked_entry_ids)
    line = create(:invoice_line_item, invoice:, timesheet_entry: nil, rate: 100, quantity: 120)
    linked_entry_ids.each do |entry_id|
      create(:invoice_line_item_time_entry, invoice_line_item: line, timesheet_entry_id: entry_id)
    end
    line
  end

  # One direct line on the first entry and one aggregate line linking the second.
  def locking_spec_mixed_lines(invoice, entry_ids)
    direct_entry_id, aggregate_entry_id = entry_ids
    locking_spec_direct_line(invoice, direct_entry_id)
    locking_spec_aggregate_line(invoice, [aggregate_entry_id])
  end

  def expect_entries_state(entry_ids, locked:, bill_status: "unbilled")
    entry_ids.each do |entry_id|
      entry = owned_entry(entry_id)
      expect(entry.fetch("locked")).to be(locked),
        "entry #{entry_id}: expected locked #{locked}, got #{entry.fetch('locked')}"
      expect(entry.fetch("bill_status")).to eq(bill_status)
    end
  end

  def invoice_update_params(invoice, status:, line_items_attributes:)
    {
      invoice: {
        client_id: client.id,
        invoice_number: invoice.invoice_number,
        issue_date: invoice.issue_date.iso8601,
        due_date: invoice.due_date.iso8601,
        status:,
        currency: company.base_currency,
        invoice_line_items_attributes: line_items_attributes
      }
    }
  end

  def destroy_line_attributes(line)
    {
      id: line.id,
      name: line.name,
      date: line.date.iso8601,
      rate: line.rate,
      quantity: line.quantity,
      _destroy: true
    }
  end

  describe "draft line item edit that re-saves the invoice" do
    # Deliberate change: the per-save re-lock is retired. A totals-only re-save
    # changes no entry set, so it sends no reservation operation.
    it "keeps the draft's entries locked and writes no intent when the edit changes only the invoice totals" do
      direct_entry_id, *aggregate_entry_ids = locking_spec_entries(3)
      entry_ids = [direct_entry_id] + aggregate_entry_ids
      invoice = create(:invoice, company:, client:)
      line = locking_spec_direct_line(invoice, direct_entry_id)
      locking_spec_aggregate_line(invoice, aggregate_entry_ids)
      expect_entries_state(entry_ids, locked: true)
      amount_before = invoice.reload.amount
      intents_before = InvoiceOperationIntent.where(invoice_id: invoice.id).count

      expect_owner_state!
      InvoiceLineItem.find(line.id).update!(quantity: line.quantity + 60)

      expect(invoice.reload.amount).not_to eq(amount_before)
      expect_entries_state(entry_ids, locked: true)
      expect(InvoiceOperationIntent.where(invoice_id: invoice.id).count).to eq(intents_before)
    end
  end

  describe "L4: aggregate line removed from a draft (deliberate fix: entries no remaining line references are released)" do
    it "unlocks the linked entries when the line item is loaded fresh before destroy" do
      linked_entry_ids = locking_spec_entries(2)
      invoice = create(:invoice, company:, client:)
      line = locking_spec_aggregate_line(invoice, linked_entry_ids)
      expect_entries_state(linked_entry_ids, locked: true)

      expect_owner_state!
      InvoiceLineItem.find(line.id).destroy!

      expect(InvoiceLineItem.exists?(line.id)).to be(false)
      expect_entries_state(linked_entry_ids, locked: false)
    end

    it "unlocks the linked entries when linked_timesheet_entries is already loaded before destroy" do
      linked_entry_ids = locking_spec_entries(2)
      invoice = create(:invoice, company:, client:)
      line = locking_spec_aggregate_line(invoice, linked_entry_ids)
      expect_entries_state(linked_entry_ids, locked: true)
      preloaded_line = InvoiceLineItem.includes(:linked_timesheet_entries).find(line.id)
      expect(preloaded_line.association(:linked_timesheet_entries)).to be_loaded

      expect_owner_state!
      preloaded_line.destroy!

      expect(InvoiceLineItem.exists?(line.id)).to be(false)
      expect_entries_state(linked_entry_ids, locked: false)
    end

    it "unlocks the linked entries when the line is removed with nested _destroy through the invoice update" do
      linked_entry_ids = locking_spec_entries(2)
      invoice = create(:invoice, company:, client:)
      line = locking_spec_aggregate_line(invoice, linked_entry_ids)
      expect_entries_state(linked_entry_ids, locked: true)

      expect_owner_state!
      send_request :patch, api_v1_invoice_path(invoice),
        params: invoice_update_params(invoice, status: "draft", line_items_attributes: [destroy_line_attributes(line)]),
        headers: auth_headers(admin)

      expect(response).to have_http_status(:ok)
      expect(InvoiceLineItem.exists?(line.id)).to be(false)
      expect_entries_state(linked_entry_ids, locked: false)
    end

    it "unlocks the linked entries when the draft is bulk deleted" do
      linked_entry_ids = locking_spec_entries(2)
      invoice = create(:invoice, company:, client:)
      locking_spec_aggregate_line(invoice, linked_entry_ids)
      expect_entries_state(linked_entry_ids, locked: true)

      expect_owner_state!
      send_request :post, api_v1_invoices_bulk_deletion_index_path,
        params: { invoices_ids: [invoice.id] },
        headers: auth_headers(admin)

      expect(response).to have_http_status(:no_content)
      expect(Invoice.exists?(invoice.id)).to be(false)
      expect_entries_state(linked_entry_ids, locked: false)
    end
  end

  describe "L4: direct line removed from a draft" do
    it "unlocks the line's direct entry when the line item is loaded fresh before destroy" do
      entry_ids = locking_spec_entries(1)
      invoice = create(:invoice, company:, client:)
      line = locking_spec_direct_line(invoice, entry_ids.first)
      expect_entries_state(entry_ids, locked: true)

      expect_owner_state!
      InvoiceLineItem.find(line.id).destroy!

      expect(InvoiceLineItem.exists?(line.id)).to be(false)
      expect_entries_state(entry_ids, locked: false)
    end
  end

  describe "L2: discarding a draft (deliberate fix: its reservations are released)" do
    it "ends with the draft's entries unlocked, and the invoice-number rename does not lock them again" do
      entry_ids = locking_spec_entries(2)
      invoice = create(:invoice, company:, client:)
      locking_spec_mixed_lines(invoice, entry_ids)
      # Reached through line creation, so the discard releases real reservations.
      expect_entries_state(entry_ids, locked: true)
      number_before = invoice.reload.invoice_number
      intents_before = InvoiceOperationIntent.where(invoice_id: invoice.id).count

      expect_owner_state!
      send_request :delete, api_v1_invoice_path(invoice), headers: auth_headers(admin)

      expect(response).to have_http_status(:success)
      expect(invoice.reload).to be_discarded
      expect(invoice.invoice_number).not_to eq(number_before)
      expect_entries_state(entry_ids, locked: false)
      # One operation for the discard; the rename save that follows sends none.
      expect(InvoiceOperationIntent.where(invoice_id: invoice.id).count).to eq(intents_before + 1)
    end
  end

  describe "L3: discarding a non-draft" do
    it "leaves the invoice's entries locked" do
      entry_ids = locking_spec_entries(2)
      invoice = locking_spec_sent_invoice { |draft| locking_spec_mixed_lines(draft, entry_ids) }
      expect_entries_state(entry_ids, locked: true)

      expect_owner_state!
      send_request :delete, api_v1_invoice_path(invoice), headers: auth_headers(admin)

      expect(response).to have_http_status(:success)
      expect(invoice.reload).to be_discarded
      expect_entries_state(entry_ids, locked: true)
    end
  end

  describe "L4: line removed from a non-draft" do
    it "leaves the entries locked when the line item is destroyed" do
      direct_entry_id, linked_entry_id = entry_ids = locking_spec_entries(2)
      direct_line = aggregate_line = nil
      locking_spec_sent_invoice do |draft|
        direct_line = locking_spec_direct_line(draft, direct_entry_id)
        aggregate_line = locking_spec_aggregate_line(draft, [linked_entry_id])
      end
      expect_entries_state(entry_ids, locked: true)

      expect_owner_state!
      InvoiceLineItem.find(direct_line.id).destroy!
      InvoiceLineItem.includes(:linked_timesheet_entries).find(aggregate_line.id).destroy!

      expect(InvoiceLineItem.exists?(direct_line.id)).to be(false)
      expect(InvoiceLineItem.exists?(aggregate_line.id)).to be(false)
      expect_entries_state(entry_ids, locked: true)
    end

    it "leaves the entries locked when the line is removed from a sent invoice with nested _destroy" do
      direct_entry_id, linked_entry_id = entry_ids = locking_spec_entries(2)
      direct_line = aggregate_line = nil
      invoice = locking_spec_sent_invoice do |draft|
        direct_line = locking_spec_direct_line(draft, direct_entry_id)
        aggregate_line = locking_spec_aggregate_line(draft, [linked_entry_id])
      end
      expect_entries_state(entry_ids, locked: true)

      expect_owner_state!
      send_request :patch, api_v1_invoice_path(invoice),
        params: invoice_update_params(
          invoice,
          status: "sent",
          line_items_attributes: [destroy_line_attributes(direct_line), destroy_line_attributes(aggregate_line)]
        ),
        headers: auth_headers(admin)

      expect(response).to have_http_status(:ok)
      expect(InvoiceLineItem.exists?(direct_line.id)).to be(false)
      expect(InvoiceLineItem.exists?(aggregate_line.id)).to be(false)
      expect_entries_state(entry_ids, locked: true)
    end
  end

  describe "L6: sending an invoice" do
    it "leaves the entries locked and unbilled" do
      entry_ids = locking_spec_entries(2)
      invoice = create(:invoice, company:, client:)
      locking_spec_mixed_lines(invoice, entry_ids)
      expect_entries_state(entry_ids, locked: true)

      expect_owner_state!
      send_request :post, send_invoice_api_v1_invoice_path(id: invoice.id),
        params: { invoice_email: { subject: "Invoice", recipients: [client.email], message: "Please pay" } },
        headers: auth_headers(admin)

      expect(response).to have_http_status(:ok)
      expect(invoice.reload).to be_sent
      expect_entries_state(entry_ids, locked: true, bill_status: "unbilled")
    end
  end

  describe "bulk hard delete of a non-draft invoice" do
    it "removes the invoice and leaves its entries locked with no invoice (orphans)" do
      entry_ids = locking_spec_entries(2)
      invoice = locking_spec_sent_invoice { |draft| locking_spec_mixed_lines(draft, entry_ids) }
      expect_entries_state(entry_ids, locked: true)

      expect_owner_state!
      send_request :post, api_v1_invoices_bulk_deletion_index_path,
        params: { invoices_ids: [invoice.id] },
        headers: auth_headers(admin)

      expect(response).to have_http_status(:no_content)
      expect(Invoice.exists?(invoice.id)).to be(false)
      expect(InvoiceLineItem.where(timesheet_entry_id: entry_ids)).to be_empty
      expect(InvoiceLineItemTimeEntry.where(timesheet_entry_id: entry_ids)).to be_empty
      expect_entries_state(entry_ids, locked: true)
    end
  end

  describe "an entry already on a kept invoice put on a second one (deliberate fix)" do
    it "refuses the second invoice with entry is on another invoice and leaves the entry on the first" do
      entry_id, = locking_spec_entries(1)
      holder = create(:invoice, company:, client:)
      locking_spec_direct_line(holder, entry_id)
      expect_entries_state([entry_id], locked: true)

      expect_owner_state!
      expect {
        send_request :post, api_v1_invoices_path, params: {
          invoice: {
            client_id: client.id,
            invoice_number: "LOCK-SECOND-1",
            issue_date: Date.current.iso8601,
            due_date: (Date.current + 30).iso8601,
            status: "draft",
            currency: company.base_currency,
            invoice_line_items_attributes: [
              { name: "Second", date: Date.current.iso8601, rate: 100, quantity: 60, timesheet_entry_id: entry_id }
            ]
          }
        }, headers: auth_headers(admin)
      }.not_to change(Invoice, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["errors"]).to eq("entry is on another invoice")
      expect(InvoiceLineItem.where(timesheet_entry_id: entry_id).pluck(:invoice_id)).to eq([holder.id])
      expect_entries_state([entry_id], locked: true)
    end
  end
end
