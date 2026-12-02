# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::OtherInvoiceClaimCheck do
  context "more tests 2" do
    it "another company's kept invoice claim on an entry never refuses or reveals itself to a draft of a different company, while the owning company's draft is refused" do
      owner_company = create(:company)
      owner_client = create(:client, company: owner_company)
      owner_project = create(:project, client: owner_client, billable: true)
      owner_user = create(:user, current_workspace_id: owner_company.id)
      entry = create(:timesheet_entry, user: owner_user, project: owner_project, bill_status: "unbilled")
      sent = create(:invoice, company: owner_company, client: owner_client, status: :sent)
      create(:invoice_line_item, invoice: sent, timesheet_entry: entry, rate: 100, quantity: 60)

      other_company = create(:company)
      other_client = create(:client, company: other_company)
      other_draft = create(:invoice, company: other_company, client: other_client)
      owner_draft = create(:invoice, company: owner_company, client: owner_client)

      request_for = lambda do |company_id, invoice_id|
        Invoices::ReservationRequest.new(
          company_id:, invoice_id:, operation_id: SecureRandom.uuid,
          generation: TimekeepingOwnership.current.generation, disposition: "active", entries: [entry.id]
        )
      end
      check = described_class.new

      # The claim check reads only the request company's invoices, so a draft of
      # another company learns nothing about where this entry is billed; the
      # service answers that entry as not_found instead.
      expect(check.conflicts(request_for.call(other_company.id, other_draft.id))).to eq([])

      # "In the timekeeping owner state, a draft prepare for an entry claimed only by a kept (sent after cutover) invoice's lines or holdings is refused, and the KTD9 example passes in the timekeeping state."
      expect(check.conflicts(request_for.call(owner_company.id, owner_draft.id)))
        .to eq([{ entry_id: entry.id, reason: "on_another_invoice" }])
    end
  end

  context "more tests 3" do
    it "another company's kept invoice lines and holding never refuse a request, while the request company's own sent invoice line does" do
      company = create(:company)
      client = create(:client, company:)
      project = create(:project, client:, billable: true)
      user = create(:user, current_workspace_id: company.id)
      other_company = create(:company)
      other_client = create(:client, company: other_company)

      cross_company_entry = create(:timesheet_entry, user:, project:, bill_status: "unbilled")
      same_company_entry = create(:timesheet_entry, user:, project:, bill_status: "unbilled")

      # Another tenant's sent invoice names the request company's entry through a
      # direct line and an active holding. The claim check is scoped to the
      # request's company, so these rows must not decide the request.
      other_sent = create(:invoice, company: other_company, client: other_client, status: :sent)
      now = Time.current
      InvoiceLineItem.insert_all!([
        { invoice_id: other_sent.id, timesheet_entry_id: cross_company_entry.id, name: "Other tenant",
          description: "other tenant line", date: Date.current, rate: 100, quantity: 1,
          created_at: now, updated_at: now }
      ])
      InvoiceEntryHolding.where(company_id: other_company.id, invoice_id: other_sent.id).delete_all
      InvoiceEntryHolding.create!(company_id: other_company.id, invoice_id: other_sent.id,
                                  entry_ids: [cross_company_entry.id], disposition: "active")

      # The request company's own sent invoice claims the second entry through a
      # line only, so the check is shown to refuse inside the tenant.
      same_company_sent = create(:invoice, company:, client:, status: :sent)
      create(:invoice_line_item, invoice: same_company_sent, timesheet_entry_id: same_company_entry.id,
                                 rate: 100, quantity: 60)
      InvoiceEntryHolding.where(company_id: company.id, invoice_id: same_company_sent.id).delete_all

      draft = create(:invoice, company:, client:)
      request = Invoices::ReservationRequest.new(
        company_id: company.id, invoice_id: draft.id, operation_id: SecureRandom.uuid,
        generation: TimekeepingOwnership.current.generation, disposition: "active",
        entries: [cross_company_entry.id, same_company_entry.id].sort
      )

      conflicts = described_class.new.conflicts(request)

      expect(conflicts).to eq([{ entry_id: same_company_entry.id, reason: "on_another_invoice" }])
    end
  end

  context "more tests 4" do
    # "In the timekeeping owner state, a draft prepare for an entry claimed only by a kept (sent after cutover) invoice's lines or holdings is refused, and the KTD9 example passes in the timekeeping state."
    it "conflicts names only the entry a kept sent invoice's grouped line claims, and ignores a discarded invoice's line" do
      company = create(:company)
      client_row = create(:client, company:)
      project = create(:project, client: client_row, billable: true)
      user = create(:user, current_workspace_id: company.id)
      create(:employment, company:, user:)
      grouped_entry = create(:timesheet_entry, user:, project:, bill_status: "unbilled")
      discarded_entry = create(:timesheet_entry, user:, project:, bill_status: "unbilled")
      free_entry = create(:timesheet_entry, user:, project:, bill_status: "unbilled")

      sent = create(:invoice, company:, client: client_row, status: :sent)
      aggregate = create(:invoice_line_item, invoice: sent, timesheet_entry: nil, rate: 100, quantity: 60)
      create(:invoice_line_item_time_entry, invoice_line_item: aggregate, timesheet_entry_id: grouped_entry.id)
      InvoiceEntryHolding.where(company_id: company.id, invoice_id: sent.id).delete_all

      discarded = create(:invoice, company:, client: client_row, status: :sent)
      create(:invoice_line_item, invoice: discarded, timesheet_entry_id: discarded_entry.id, rate: 100, quantity: 60)
      InvoiceEntryHolding.where(company_id: company.id, invoice_id: discarded.id).delete_all
      discarded.update_column(:discarded_at, Time.current)

      draft = create(:invoice, company:, client: client_row)
      request = Invoices::ReservationRequest.new(
        company_id: company.id, invoice_id: draft.id, operation_id: SecureRandom.uuid,
        generation: 2, disposition: "active", entries: [grouped_entry.id, discarded_entry.id, free_entry.id].sort
      )

      conflicts = described_class.new.conflicts(request)

      expect(conflicts).to eq([{ entry_id: grouped_entry.id, reason: "on_another_invoice" }])
    end
  end

  context "claim shapes and the per-entry lock" do
    let(:claim_check_company) { create(:company) }
    let(:claim_check_client) { create(:client, company: claim_check_company) }
    let(:claim_check_project) { create(:project, client: claim_check_client, billable: true) }
    let(:claim_check_user) { create(:user, current_workspace_id: claim_check_company.id) }

    def claim_check_entry
      create(:timesheet_entry, user: claim_check_user, project: claim_check_project, bill_status: "unbilled")
    end

    def claim_check_invoice(**attributes)
      create(:invoice, company: claim_check_company, client: claim_check_client, **attributes)
    end

    def claim_check_request(invoice_id, entry_ids)
      Invoices::ReservationRequest.new(
        company_id: claim_check_company.id, invoice_id:, operation_id: SecureRandom.uuid,
        generation: 2, disposition: "active", entries: entry_ids.sort
      )
    end

    # Leaves the invoice claiming its entries only through what the example
    # adds, not through the holding the invoice factory may have written.
    def claim_check_clear_holding(invoice)
      InvoiceEntryHolding.where(company_id: claim_check_company.id, invoice_id: invoice.id).delete_all
    end

    it "refuses an entry a kept sent invoice claims only through an active holding, with no line" do
      entry = claim_check_entry
      sent = claim_check_invoice(status: :sent)
      claim_check_clear_holding(sent)
      InvoiceEntryHolding.create!(company_id: claim_check_company.id, invoice_id: sent.id,
                                  entry_ids: [entry.id], disposition: "active")
      draft = claim_check_invoice

      expect(described_class.new.conflicts(claim_check_request(draft.id, [entry.id])))
        .to eq([{ entry_id: entry.id, reason: "on_another_invoice" }])
    end

    it "does not refuse a draft for entries only its own holding and own lines claim" do
      direct_entry = claim_check_entry
      held_entry = claim_check_entry
      draft = claim_check_invoice
      create(:invoice_line_item, invoice: draft, timesheet_entry_id: direct_entry.id, rate: 100, quantity: 60)
      claim_check_clear_holding(draft)
      InvoiceEntryHolding.create!(company_id: claim_check_company.id, invoice_id: draft.id,
                                  entry_ids: [direct_entry.id, held_entry.id].sort, disposition: "active")

      expect(described_class.new.conflicts(claim_check_request(draft.id, [direct_entry.id, held_entry.id])))
        .to eq([])
    end

    it "does not refuse an entry the draft's own active holding lists, even when another kept invoice's line names it" do
      entry = claim_check_entry
      sent = claim_check_invoice(status: :sent)
      create(:invoice_line_item, invoice: sent, timesheet_entry_id: entry.id, rate: 100, quantity: 60)
      claim_check_clear_holding(sent)
      draft = claim_check_invoice
      claim_check_clear_holding(draft)
      InvoiceEntryHolding.create!(company_id: claim_check_company.id, invoice_id: draft.id,
                                  entry_ids: [entry.id], disposition: "active")

      expect(described_class.new.conflicts(claim_check_request(draft.id, [entry.id]))).to eq([])
    end

    it "refuses an entry the draft's own holding only retains when another kept invoice's line names it" do
      entry = claim_check_entry
      sent = claim_check_invoice(status: :sent)
      create(:invoice_line_item, invoice: sent, timesheet_entry_id: entry.id, rate: 100, quantity: 60)
      claim_check_clear_holding(sent)
      draft = claim_check_invoice
      claim_check_clear_holding(draft)
      InvoiceEntryHolding.create!(company_id: claim_check_company.id, invoice_id: draft.id,
                                  entry_ids: [entry.id], disposition: "retained")

      expect(described_class.new.conflicts(claim_check_request(draft.id, [entry.id])))
        .to eq([{ entry_id: entry.id, reason: "on_another_invoice" }])
    end

    it "does not refuse for a discarded invoice's active holding" do
      entry = claim_check_entry
      discarded = claim_check_invoice(status: :sent)
      claim_check_clear_holding(discarded)
      InvoiceEntryHolding.create!(company_id: claim_check_company.id, invoice_id: discarded.id,
                                  entry_ids: [entry.id], disposition: "active")
      discarded.update_column(:discarded_at, Time.current)
      draft = claim_check_invoice

      expect(described_class.new.conflicts(claim_check_request(draft.id, [entry.id]))).to eq([])
    end

    it "takes the claim lock for an entry id that has no timesheet entry row" do
      missing_entry_id = (TimesheetEntry.maximum(:id) || 0) + 1_000_000
      draft = claim_check_invoice
      key = described_class.lock_key(claim_check_company.id, missing_entry_id)

      ApplicationRecord.transaction do
        expect(described_class.new.conflicts(claim_check_request(draft.id, [missing_entry_id]))).to eq([])

        # A second connection to the same database cannot take the lock while
        # the check's transaction is open.
        acquired = InvoiceOperationsRecord.with_connection do |other_connection|
          sql = ApplicationRecord.sanitize_sql_array(["SELECT pg_try_advisory_lock(hashtextextended(?, 0))", key])
          other_connection.select_value(sql).tap do |taken|
            if taken
              other_connection.select_value(
                ApplicationRecord.sanitize_sql_array(["SELECT pg_advisory_unlock(hashtextextended(?, 0))", key])
              )
            end
          end
        end
        expect(acquired).to be(false)
      end
    end

    it "without waiting, returns nil while another transaction holds a claim lock and the conflicts once it is free" do
      entry = claim_check_entry
      sent = claim_check_invoice(status: :sent)
      create(:invoice_line_item, invoice: sent, timesheet_entry_id: entry.id, rate: 100, quantity: 60)
      claim_check_clear_holding(sent)
      draft = claim_check_invoice
      request = claim_check_request(draft.id, [entry.id])
      key = described_class.lock_key(claim_check_company.id, entry.id)
      lock_sql = ->(function) { ApplicationRecord.sanitize_sql_array(["SELECT #{function}(hashtextextended(?, 0))", key]) }

      held = InvoiceOperationsRecord.with_connection do |other_connection|
        other_connection.select_value(lock_sql.call("pg_advisory_lock"))
        described_class.new.conflicts(request)
      ensure
        other_connection.select_value(lock_sql.call("pg_advisory_unlock"))
      end

      expect(held).to be_nil
      expect(described_class.new.conflicts(request))
        .to eq([{ entry_id: entry.id, reason: "on_another_invoice" }])
    end

    it "returns no conflicts and runs no query for an empty entry list" do
      draft = claim_check_invoice
      request = claim_check_request(draft.id, [])
      queries = []
      callback = ->(*, payload) { queries << payload[:sql] }

      conflicts = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        described_class.new.conflicts(request)
      end

      expect(conflicts).to eq([])
      expect(queries).to eq([])
    end
  end

  context "more tests 5" do
    it "called with no keyword, returns nil at once while another transaction holds a claim lock instead of waiting for it, and the conflicts once the lock is free" do
      company = create(:company)
      client = create(:client, company:)
      project = create(:project, client:, billable: true)
      user = create(:user, current_workspace_id: company.id)
      entry = create(:timesheet_entry, user:, project:, bill_status: "unbilled")
      sent = create(:invoice, company:, client:, status: :sent)
      create(:invoice_line_item, invoice: sent, timesheet_entry_id: entry.id, rate: 100, quantity: 60)
      InvoiceEntryHolding.where(company_id: company.id, invoice_id: sent.id).delete_all
      draft = create(:invoice, company:, client:)
      request = Invoices::ReservationRequest.new(
        company_id: company.id, invoice_id: draft.id, operation_id: SecureRandom.uuid,
        generation: 2, disposition: "active", entries: [entry.id]
      )
      key = described_class.lock_key(company.id, entry.id)
      lock_sql = ->(function) { ApplicationRecord.sanitize_sql_array(["SELECT #{function}(hashtextextended(?, 0))", key]) }

      # A lock wait now fails fast with ActiveRecord::LockWaitTimeout, so a
      # conflicts that still waits on the busy lock fails this example rather
      # than hanging the suite.
      ApplicationRecord.connection.execute("SET lock_timeout = '2s'")
      begin
        # "OtherInvoiceClaimCheck#conflicts no longer accepts a wait: keyword and never calls lock_entries, so it can only try the locks without waiting and return nil when one is busy."
        held = InvoiceOperationsRecord.with_connection do |other_connection|
          other_connection.select_value(lock_sql.call("pg_advisory_lock"))
          described_class.new.conflicts(request)
        ensure
          other_connection.select_value(lock_sql.call("pg_advisory_unlock"))
        end
      ensure
        ApplicationRecord.connection.execute("RESET lock_timeout")
      end

      expect(held).to be_nil
      expect(described_class.new.conflicts(request))
        .to eq([{ entry_id: entry.id, reason: "on_another_invoice" }])
    end
  end

  context "more tests 6" do
    it "rejects a wait: keyword with ArgumentError" do
      company = create(:company)
      client = create(:client, company:)
      project = create(:project, client:, billable: true)
      user = create(:user, current_workspace_id: company.id)
      entry = create(:timesheet_entry, user:, project:, bill_status: "unbilled")
      draft = create(:invoice, company:, client:)
      request = Invoices::ReservationRequest.new(
        company_id: company.id, invoice_id: draft.id, operation_id: SecureRandom.uuid,
        generation: 2, disposition: "active", entries: [entry.id]
      )

      # "OtherInvoiceClaimCheck#conflicts no longer accepts a wait: keyword and never calls lock_entries, so it can only try the locks without waiting and return nil when one is busy."
      expect { described_class.new.conflicts(request, wait: true) }.to raise_error(ArgumentError)
      expect { described_class.new.conflicts(request, wait: false) }.to raise_error(ArgumentError)
    end
  end

  context "more tests 7" do
    context "conflicts never waits for a busy claim lock" do
      it "conflicts called with no keyword returns nil at once while another transaction holds a claim lock, and the conflicts once it is free" do
        company = create(:company)
        client = create(:client, company:)
        project = create(:project, client:, billable: true)
        user = create(:user, current_workspace_id: company.id)
        entry = create(:timesheet_entry, user:, project:, bill_status: "unbilled")
        sent = create(:invoice, company:, client:, status: :sent)
        create(:invoice_line_item, invoice: sent, timesheet_entry_id: entry.id, rate: 100, quantity: 60)
        InvoiceEntryHolding.where(company_id: company.id, invoice_id: sent.id).delete_all
        draft = create(:invoice, company:, client:)
        request = Invoices::ReservationRequest.new(
          company_id: company.id, invoice_id: draft.id, operation_id: SecureRandom.uuid,
          generation: 2, disposition: "active", entries: [entry.id]
        )
        key = described_class.lock_key(company.id, entry.id)
        lock_sql = ->(function) { ApplicationRecord.sanitize_sql_array(["SELECT #{function}(hashtextextended(?, 0))", key]) }

        held = InvoiceOperationsRecord.with_connection do |other_connection|
          other_connection.select_value(lock_sql.call("pg_advisory_lock"))
          # A waiting implementation raises ActiveRecord::LockWaitTimeout here
          # instead of hanging the suite; a try-lock implementation is unaffected.
          ApplicationRecord.transaction(requires_new: true) do
            ApplicationRecord.connection.execute("SET LOCAL lock_timeout = '2s'")
            result = described_class.new.conflicts(request)
            raise ActiveRecord::Rollback unless result.nil?

            result
          end
        ensure
          other_connection.select_value(lock_sql.call("pg_advisory_unlock"))
        end

        # "OtherInvoiceClaimCheck#conflicts no longer accepts a wait: keyword and never calls lock_entries, so it can only try the locks without waiting and return nil when one is busy."
        expect(held).to be_nil
        expect(described_class.new.conflicts(request))
          .to eq([{ entry_id: entry.id, reason: "on_another_invoice" }])
      end
    end
  end

  context "more tests 8" do
    context "conflicts takes no wait keyword" do
      it "conflicts rejects a wait: keyword with ArgumentError" do
        company = create(:company)
        client = create(:client, company:)
        draft = create(:invoice, company:, client:)
        request = Invoices::ReservationRequest.new(
          company_id: company.id, invoice_id: draft.id, operation_id: SecureRandom.uuid,
          generation: 2, disposition: "active", entries: []
        )

        # "OtherInvoiceClaimCheck#conflicts no longer accepts a wait: keyword and never calls lock_entries, so it can only try the locks without waiting and return nil when one is busy."
        expect { described_class.new.conflicts(request, wait: true) }.to raise_error(ArgumentError, /wait/)
        expect { described_class.new.conflicts(request, wait: false) }.to raise_error(ArgumentError, /wait/)
        expect(described_class.instance_method(:conflicts).parameters.map(&:last)).not_to include(:wait)
      end
    end
  end

  context "more tests 9" do
    it "conflicts called with no keyword finds the conflict without ever taking the waiting lock_entries lock" do
      company = create(:company)
      client = create(:client, company:)
      project = create(:project, client:, billable: true)
      user = create(:user, current_workspace_id: company.id)
      entry = create(:timesheet_entry, user:, project:, bill_status: "unbilled")
      sent = create(:invoice, company:, client:, status: :sent)
      create(:invoice_line_item, invoice: sent, timesheet_entry_id: entry.id, rate: 100, quantity: 60)
      InvoiceEntryHolding.where(company_id: company.id, invoice_id: sent.id).delete_all
      draft = create(:invoice, company:, client:)
      request = Invoices::ReservationRequest.new(
        company_id: company.id, invoice_id: draft.id, operation_id: SecureRandom.uuid,
        generation: 2, disposition: "active", entries: [entry.id]
      )
      allow(described_class).to receive(:lock_entries).and_call_original

      # "OtherInvoiceClaimCheck#conflicts no longer accepts a wait: keyword and never calls lock_entries, so it can only try the locks without waiting and return nil when one is busy."
      conflicts = described_class.new.conflicts(request)

      expect(conflicts).to eq([{ entry_id: entry.id, reason: "on_another_invoice" }])
      expect(described_class).not_to have_received(:lock_entries)
    end
  end

  context "more tests 10" do
    context "conflicts without a wait keyword" do
      it "rejects a wait: keyword in either form instead of choosing a lock mode from it" do
        company = create(:company)
        client = create(:client, company:)
        project = create(:project, client:, billable: true)
        user = create(:user, current_workspace_id: company.id)
        entry = create(:timesheet_entry, user:, project:, bill_status: "unbilled")
        draft = create(:invoice, company:, client:)
        request = Invoices::ReservationRequest.new(
          company_id: company.id, invoice_id: draft.id, operation_id: SecureRandom.uuid,
          generation: 2, disposition: "active", entries: [entry.id]
        )
        check = described_class.new

        # "OtherInvoiceClaimCheck#conflicts no longer accepts a wait: keyword and never calls lock_entries, so it can only try the locks without waiting and return nil when one is busy."
        # A caller that still asks for waiting must fail at the call site rather than silently get a lock mode.
        expect { check.conflicts(request, wait: true) }.to raise_error(ArgumentError, /wait/)
        expect { check.conflicts(request, wait: false) }.to raise_error(ArgumentError, /wait/)
      end
    end
  end

  context "more tests 11" do
    context "conflicts under a busy claim lock" do
      it "with no keyword, returns nil rather than waiting or answering [] when only a later entry of the request is locked by another transaction" do
        company = create(:company)
        client = create(:client, company:)
        project = create(:project, client:, billable: true)
        user = create(:user, current_workspace_id: company.id)
        free_entry = create(:timesheet_entry, user:, project:, bill_status: "unbilled")
        claimed_entry = create(:timesheet_entry, user:, project:, bill_status: "unbilled")
        sent = create(:invoice, company:, client:, status: :sent)
        create(:invoice_line_item, invoice: sent, timesheet_entry_id: claimed_entry.id, rate: 100, quantity: 60)
        InvoiceEntryHolding.where(company_id: company.id, invoice_id: sent.id).delete_all
        draft = create(:invoice, company:, client:)
        request = Invoices::ReservationRequest.new(
          company_id: company.id, invoice_id: draft.id, operation_id: SecureRandom.uuid,
          generation: 2, disposition: "active", entries: [free_entry.id, claimed_entry.id].sort
        )
        busy_entry_id = [free_entry.id, claimed_entry.id].max
        key = described_class.lock_key(company.id, busy_entry_id)
        lock_sql = ->(function) { ApplicationRecord.sanitize_sql_array(["SELECT #{function}(hashtextextended(?, 0))", key]) }

        # A waiting lock would block this single-threaded example for ever, because the
        # holder below only releases after the call returns. The timeout turns a wait
        # into an error so the example fails instead of hanging.
        ApplicationRecord.connection.execute("SET LOCAL lock_timeout = '2s'")

        held = InvoiceOperationsRecord.with_connection do |other_connection|
          other_connection.select_value(lock_sql.call("pg_advisory_lock"))
          described_class.new.conflicts(request)
        ensure
          other_connection.select_value(lock_sql.call("pg_advisory_unlock"))
        end

        # "OtherInvoiceClaimCheck#conflicts no longer accepts a wait: keyword and never calls lock_entries, so it can only try the locks without waiting and return nil when one is busy."
        # nil, not []: an empty list would tell the caller no entry is claimed while the claim was never read.
        expect(held).to be_nil
        expect(described_class.new.conflicts(request))
          .to eq([{ entry_id: claimed_entry.id, reason: "on_another_invoice" }])
      ensure
        ApplicationRecord.connection.execute("SET LOCAL lock_timeout = 0") unless ApplicationRecord.connection.transaction_open? == false
      end
    end
  end
end
