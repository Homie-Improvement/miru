# frozen_string_literal: true

# == Schema Information
#
# Table name: invoice_line_items
#
#  id                 :bigint           not null, primary key
#  date               :date
#  description        :text
#  name               :string
#  quantity           :integer          default(1)
#  rate               :decimal(20, 2)   default(0.0)
#  created_at         :datetime         not null
#  updated_at         :datetime         not null
#  invoice_id         :bigint           not null
#  timesheet_entry_id :bigint
#
# Indexes
#
#  index_invoice_line_items_on_invoice_id          (invoice_id)
#  index_invoice_line_items_on_timesheet_entry_id  (timesheet_entry_id)
#
# Foreign Keys
#
#  fk_rails_...  (invoice_id => invoices.id)
#
require "rails_helper"

# Entries are arranged in the store that owns them in the selected ownership state, all before
# an example's first line: in the timekeeping state a later arrangement reloads the live store
# and would drop the reservations earlier lines made. The live Timekeeping app reads company,
# user and project rows on its own connections, so the rows are committed.
RSpec.describe InvoiceLineItem, type: :model, committed_data: true do
  subject { build(:invoice_line_item) }

  # An entry id that neither the owning store nor timesheet_entries holds, so no state finds it.
  def line_item_spec_missing_entry_id
    known_ids = owned_entries(include_discarded: true).pluck("id") << TimesheetEntry.unscoped.maximum(:id).to_i
    known_ids.max + 1_000
  end

  # count lines, each on its own draft invoice of one client and on its own owned entry.
  def line_item_spec_lines_on_owned_entries(count)
    client = create(:client)
    project = create(:project, client:, billable: true)
    user = create(:user, current_workspace: client.company)
    row = { company: client.company, user:, project:, bill_status: "unbilled" }
    arrange_owned_entries(Array.new(count, row)).map do |entry_id|
      create(:invoice_line_item, invoice: create(:invoice, client:), timesheet_entry_id: entry_id)
    end
  end

  describe "Validations" do
    describe "validate presence of" do
      it do
        expect_owner_state!
        is_expected.to validate_presence_of(:name)
      end

      it do
        expect_owner_state!
        is_expected.to validate_presence_of(:date)
      end

      it do
        expect_owner_state!
        is_expected.to validate_presence_of(:rate)
      end

      it do
        expect_owner_state!
        is_expected.to validate_presence_of(:quantity)
      end
    end

    describe "validate numericality of" do
      it do
        expect_owner_state!
        is_expected.to validate_numericality_of(:quantity).is_greater_than_or_equal_to(0)
      end

      it do
        expect_owner_state!
        is_expected.to validate_numericality_of(:rate).is_greater_than_or_equal_to(0)
      end
    end

    describe "timesheet entry reference" do
      # Saved first, so the live Timekeeping app can read the invoice's company when a save
      # asks it about the line's entry.
      let(:saved_invoice) { create(:invoice) }

      it "is invalid when timesheet_entry_id names no entry" do
        line_item = build(:invoice_line_item, invoice: saved_invoice, timesheet_entry: nil)
        line_item.timesheet_entry_id = line_item_spec_missing_entry_id

        expect_owner_state!
        expect_entry_reference_refused(line_item, attribute: :timesheet_entry)
      end

      it "is invalid when timesheet_entry_id is 0, which names no entry" do
        line_item = build(:invoice_line_item, invoice: saved_invoice, timesheet_entry: nil)
        line_item.timesheet_entry_id = 0

        expect_owner_state!
        expect_entry_reference_refused(line_item, attribute: :timesheet_entry)
      end

      it "is valid with no timesheet entry, as a manual line" do
        line_item = build(:invoice_line_item, timesheet_entry: nil)

        expect_owner_state!
        expect(line_item).to be_valid
      end
    end
  end

  describe "company of the timesheet entries" do
    let(:invoice) { create(:invoice) }
    let(:other_company) { create(:company) }
    let(:same_company_project) { create(:project, client: invoice.client, billable: true) }
    let(:same_company_user) { create(:user, current_workspace: invoice.company) }
    let(:other_company_project) do
      create(:project, client: create(:client, company: other_company), billable: true)
    end
    let(:other_company_user) { create(:user, current_workspace: other_company) }

    # Every entry an example can use, arranged in one call before any line. The mislabelled
    # entry's project is in the invoice's company but its owner row names the other company.
    let!(:owned_entry_ids) do
      same_company_row = { company: invoice.company, user: same_company_user, project: same_company_project,
                           bill_status: "unbilled" }
      ids = arrange_owned_entries([
        same_company_row,
        { company: other_company, user: other_company_user, project: other_company_project, bill_status: "unbilled" },
        same_company_row,
        same_company_row.merge(company: other_company)
      ])
      %i[same other replacement mislabelled].zip(ids).to_h
    end
    # The model code under test loads entries as TimesheetEntry records, so each owned entry is
    # handed to it through its projection row.
    let(:same_company_entry) { TimesheetEntry.find(owned_entry_ids.fetch(:same)) }
    let(:other_company_entry) { TimesheetEntry.find(owned_entry_ids.fetch(:other)) }
    let(:replacement_entry) { TimesheetEntry.find(owned_entry_ids.fetch(:replacement)) }
    let(:mislabelled_entry) do
      # The legacy save callback refills company_id from the project, so the projection row is
      # given the owner's company without callbacks.
      entry = TimesheetEntry.find(owned_entry_ids.fetch(:mislabelled))
      entry.update_column(:company_id, other_company.id)
      entry.reload
    end
    # entries.company_id is NOT NULL in Timekeeping and in the prepared store, so an entry with no
    # company can exist only as a timesheet_entries row. It is arranged in the legacy store in every
    # state, so in the timekeeping and rollback states this case does not reach the owning store.
    let(:null_company_entry) do
      entry_id, = arrange_owned_entries(
        [{ company: invoice.company, user: same_company_user, project: same_company_project, bill_status: "unbilled" }],
        state: "legacy"
      )
      entry = TimesheetEntry.unscoped.find(entry_id)
      # The save callback fills company_id from the project, so it is cleared without callbacks.
      entry.update_column(:company_id, nil)
      entry.reload
    end
    let(:missing_id) { line_item_spec_missing_entry_id }

    it "is invalid when a linked timesheet entry belongs to another company" do
      line_item = build(:invoice_line_item, invoice:, timesheet_entry: nil)
      line_item.linked_timesheet_entries = [same_company_entry, other_company_entry]

      expect_owner_state!
      expect_entry_reference_refused(line_item, attribute: :linked_timesheet_entries)
    end

    it "is valid when every linked timesheet entry belongs to the invoice's company" do
      line_item = build(:invoice_line_item, invoice:, timesheet_entry: nil)
      line_item.linked_timesheet_entries = [same_company_entry]

      expect_owner_state!
      expect(line_item).to be_valid
    end

    it "is invalid when the direct timesheet entry belongs to another company" do
      line_item = build(:invoice_line_item, invoice:, timesheet_entry: other_company_entry)

      expect_owner_state!
      expect_entry_reference_refused(line_item, attribute: :timesheet_entry)
    end

    # Missing ids, other companies' ids and entries with no company must give
    # the same errors, so no response shows that an id exists elsewhere.
    it "gives the same errors for a foreign or NULL-company direct entry id as for a missing id" do
      missing_line = build(:invoice_line_item, invoice:, timesheet_entry: nil)
      missing_line.timesheet_entry_id = missing_id
      expect_owner_state!
      missing_refusal = expect_entry_reference_refused(missing_line, attribute: :timesheet_entry)

      [other_company_entry, null_company_entry].each do |entry|
        line = build(:invoice_line_item, invoice:, timesheet_entry: nil)
        line.timesheet_entry_id = entry.id

        expect(expect_entry_reference_refused(line, attribute: :timesheet_entry)).to eq(missing_refusal)

        loaded_line = build(:invoice_line_item, invoice:, timesheet_entry: entry)
        expect(expect_entry_reference_refused(loaded_line, attribute: :timesheet_entry)).to eq(missing_refusal)
      end
    end

    it "gives the same errors for foreign or NULL-company linked ids as for a missing id and links nothing" do
      missing_line = build(:invoice_line_item, invoice:, timesheet_entry: nil)
      missing_line.linked_timesheet_entry_ids = [same_company_entry.id, missing_id]
      expect_owner_state!
      missing_refusal = expect_entry_reference_refused(missing_line, attribute: :linked_timesheet_entries)

      [other_company_entry, null_company_entry].each do |entry|
        line = build(:invoice_line_item, invoice:, timesheet_entry: nil)
        line.linked_timesheet_entry_ids = [same_company_entry.id, entry.id]

        # Validation alone must refuse, so the save's own link check cannot hide a missing validation.
        expect(expect_entry_reference_refused(line, attribute: :linked_timesheet_entries)).to eq(missing_refusal)
        expect(expect_entry_reference_refused(line, attribute: :linked_timesheet_entries, via: :save))
          .to eq(missing_refusal)
        expect(line.linked_timesheet_entries).to be_empty
        expect(InvoiceLineItemTimeEntry.where(timesheet_entry_id: [same_company_entry.id, entry.id])).to be_empty
      end

      # The same company's entry alone does link, so the empty reads above can fail.
      own_line = build(:invoice_line_item, invoice:, timesheet_entry: nil)
      own_line.linked_timesheet_entry_ids = [same_company_entry.id]
      own_line.save!
      expect(own_line.reload.linked_timesheet_entries).to eq([same_company_entry])
    end

    it "refuses an entry whose project is in the invoice's company but whose stored company_id is another company or NULL" do
      # mislabelled_entry's project is in the invoice's company, so only a check
      # on the stored company refuses these rows.
      [mislabelled_entry, null_company_entry].each do |entry|
        direct_line = build(:invoice_line_item, invoice:, timesheet_entry: entry)
        expect_owner_state!
        expect_entry_reference_refused(direct_line, attribute: :timesheet_entry)

        linked_line = build(:invoice_line_item, invoice:, timesheet_entry: nil)
        linked_line.linked_timesheet_entries = [entry]
        expect_entry_reference_refused(linked_line, attribute: :linked_timesheet_entries)
      end
    end

    it "gives the same not found for linked ids assigned before the invoice is set, whether foreign or nonexistent" do
      # Nested attributes assign the ids before the line knows its invoice, so the lookup must wait for validation.
      errors_for = lambda do |entry_id|
        line = InvoiceLineItem.new(name: "Linked", date: Date.current, rate: 10, quantity: 60)
        line.linked_timesheet_entry_ids = [entry_id]
        line.invoice = invoice
        expect_entry_reference_refused(line, attribute: :linked_timesheet_entries)
      end

      expect_owner_state!
      expect(errors_for.call(other_company_entry.id)).to eq(errors_for.call(missing_id))
    end

    it "counts a persisted line with only pending linked ids as changed for autosave" do
      line = InvoiceLineItem.find(create(:invoice_line_item, invoice:, timesheet_entry: nil).id)
      expect(line.changed_for_autosave?).to be(false)

      expect_owner_state!
      line.linked_timesheet_entry_ids = [same_company_entry.id]

      # Nested invoice saves validate only children that report a change, so pending ids must count as one.
      expect(line.changed_for_autosave?).to be(true)
    end

    it "marks an existing line changed when only foreign or nonexistent linked ids are assigned, so the invoice save refuses them" do
      persisted_line = create(:invoice_line_item, invoice:, timesheet_entry: nil)
      foreign_and_missing_ids = [other_company_entry.id, missing_id]

      # Only the linked ids change, so no column is dirty; autosave must still pick the line up.
      expect_owner_state!
      refusals = foreign_and_missing_ids.map do |entry_id|
        reloaded_invoice = Invoice.find(invoice.id)
        line = reloaded_invoice.invoice_line_items.find { |item| item.id == persisted_line.id }
        expect { line.linked_timesheet_entry_ids = [entry_id] }.not_to raise_error

        expect(line.changed_for_autosave?).to be(true)
        expect_entry_reference_refused(reloaded_invoice, attribute: :"invoice_line_items.linked_timesheet_entries",
                                                         via: :save)
      end

      expect(refusals.first).to eq(refusals.last)
      expect(InvoiceLineItemTimeEntry.where(invoice_line_item_id: persisted_line.id)).to be_empty
    end

    it "writes pending linked ids of a saved line only on save, never on validation" do
      line = InvoiceLineItem.find(create(:invoice_line_item, invoice:, timesheet_entry: nil).id)
      line.linked_timesheet_entry_ids = [same_company_entry.id]

      expect_owner_state!
      expect(line).to be_valid
      expect(InvoiceLineItemTimeEntry.where(invoice_line_item_id: line.id)).to be_empty

      line.save!
      expect(InvoiceLineItemTimeEntry.where(invoice_line_item_id: line.id).pluck(:timesheet_entry_id))
        .to eq([same_company_entry.id])
    end

    it "reads zero-padded linked ids as decimal, the way the id column casts them" do
      line = create(:invoice_line_item, invoice:, timesheet_entry: nil)

      line.linked_timesheet_entry_ids = ["0#{same_company_entry.id}"]
      expect_owner_state!
      line.save!

      expect(line.reload.linked_timesheet_entries).to eq([same_company_entry])
    end

    it "clears and replaces links even when a current link no longer belongs to the invoice's company" do
      stale_entry = same_company_entry
      replacement = replacement_entry
      line = create(:invoice_line_item, invoice:, timesheet_entry: nil)
      create(:invoice_line_item_time_entry, invoice_line_item: line, timesheet_entry: stale_entry)
      stale_entry.update_column(:company_id, nil)

      line = InvoiceLineItem.find(line.id)
      line.linked_timesheet_entry_ids = [replacement.id]
      expect_owner_state!
      expect(line.save).to be(true)
      expect(line.reload.linked_timesheet_entries).to eq([replacement])

      line.linked_timesheet_entry_ids = []
      expect(line.save).to be(true)
      expect(InvoiceLineItemTimeEntry.where(invoice_line_item_id: line.id)).to be_empty
    end

    it "refuses the save when a pending linked entry stops resolving after validation" do
      line = create(:invoice_line_item, invoice:, timesheet_entry: nil)
      line.linked_timesheet_entry_ids = [same_company_entry.id]
      expect(line).to be_valid

      # Stands for another transaction moving the entry out of the company between validation and save.
      same_company_entry.update_column(:company_id, nil)

      expect_owner_state!
      expect_entry_reference_refused(line, attribute: :linked_timesheet_entries, via: :save_without_validation)
      expect(InvoiceLineItemTimeEntry.where(invoice_line_item_id: line.id)).to be_empty
    end
  end

  describe "callbacks" do
    it do
      expect_owner_state!
      is_expected.to callback(:register_reservation_change).before(:destroy)
    end
  end

  describe "Associations" do
    describe "belongs to" do
      it do
        expect_owner_state!
        is_expected.to belong_to(:invoice)
      end

      it do
        expect_owner_state!
        is_expected.to belong_to(:timesheet_entry).optional(true)
      end
    end

    describe "has many" do
      it do
        expect_owner_state!
        is_expected.to have_many(:invoice_line_item_time_entries).dependent(:destroy)
      end

      it do
        expect_owner_state!
        is_expected.to have_many(:linked_timesheet_entries).through(:invoice_line_item_time_entries)
      end
    end
  end

  describe "Class Methods" do
    describe ".total_cost_of_all_line_items" do
      let(:invoice_line_items) { line_item_spec_lines_on_owned_entries(3) }

      it "returns the number of hours multiplied by rate" do
        total_cost = invoice_line_items.sum(&:total_cost)

        expect_owner_state!
        expect(
          InvoiceLineItem.where(id: invoice_line_items.map(&:id)).total_cost_of_all_line_items
        ).to be_within(0.001).of(total_cost)
      end
    end
  end

  describe ".hours_spent" do
    let(:invoice_line_item) { line_item_spec_lines_on_owned_entries(1).first }

    it "returns the hours spent" do
      invoice_line_item
      expect_owner_state!
      expect(invoice_line_item.hours_spent).to eq(invoice_line_item.quantity.to_f / 60)
      expect(invoice_line_item.hours_spent).to be_a_kind_of(Float)
    end
  end

  describe ".minutes_spent" do
    let(:invoice_line_item) { line_item_spec_lines_on_owned_entries(1).first }

    it "returns the hours spent" do
      invoice_line_item
      expect_owner_state!
      expect(invoice_line_item.minutes_spent).to eq(invoice_line_item.quantity.to_f % 60)
      expect(invoice_line_item.minutes_spent).to be_a_kind_of(Float)
    end
  end

  describe ".time_spent" do
    let(:invoice_line_item) { line_item_spec_lines_on_owned_entries(1).first }

    describe "when quantity is 0" do
      it "returns 0" do
        invoice_line_item.quantity = 0
        expect_owner_state!
        expect(invoice_line_item.time_spent).to eq("00:00")
      end
    end

    describe "when hours is one digit" do
      it "returns a leading zero" do
        invoice_line_item.quantity = 90
        expect_owner_state!
        expect(invoice_line_item.time_spent).to eq("01:30")
      end
    end

    describe "when minutes is one digit" do
      it "returns a leading zero" do
        invoice_line_item.quantity = 61
        expect_owner_state!
        expect(invoice_line_item.time_spent).to eq("01:01")
      end
    end

    describe "when hours and minutes are two digits" do
      it "returns no leading zeros" do
        invoice_line_item.quantity = 630
        expect_owner_state!
        expect(invoice_line_item.time_spent).to eq("10:30")
      end
    end
  end

  describe ".total_cost" do
    let(:invoice_line_item) { line_item_spec_lines_on_owned_entries(1).first }

    it "returns the number of hours multiplied by rate" do
      invoice_line_item
      expect_owner_state!
      expect(invoice_line_item.total_cost).to eq((invoice_line_item.hours_spent * invoice_line_item.rate).round(3))
    end
  end

  context "more tests 2", type: :model do
    # "The legacy and rollback states keep today's invoice validation behaviour, and the 12.1 invoice specs still pass in all three states"
    it "a line naming no entry or another company's entry is refused through the current owner's own check in every ownership state" do
      invoice = create(:invoice)
      other_company = create(:company)
      foreign_project = create(:project, client: create(:client, company: other_company), billable: true)
      foreign_user = create(:user, current_workspace: other_company)
      foreign_entry_id, = arrange_owned_entries([
        { company: other_company, user: foreign_user, project: foreign_project, bill_status: "unbilled" }
      ])
      missing_id = line_item_spec_missing_entry_id

      [missing_id, foreign_entry_id].each do |entry_id|
        line = build(:invoice_line_item, invoice:, timesheet_entry: nil)
        line.timesheet_entry_id = entry_id

        expect_owner_state!
        expect_entry_reference_refused(line, attribute: :timesheet_entry)
        expect(InvoiceLineItem.where(invoice_id: invoice.id, timesheet_entry_id: entry_id)).to be_empty
      end
    end
  end

  context "more tests 3", type: :model, committed_data: true, owner_state: "timekeeping" do
    it "refuses timesheet_entry_id 0 as not_found in the timekeeping state without sending a prepare request" do
      invoice = create(:invoice)
      line_item = build(:invoice_line_item, invoice:, timesheet_entry: nil)
      line_item.timesheet_entry_id = 0

      expect_owner_state!("timekeeping")
      # The live service answers a prepare naming entry 0 with a malformed-request error, which
      # reads as retryable, so the id must be refused before any prepare is sent.
      expect_any_instance_of(Timekeeping::ReservationClient).not_to receive(:prepare)

      refusal = nil
      expect { line_item.save }.to raise_error(Invoices::OperationErrors::Refused) { |error| refusal = error }
      expect(refusal.outcome.conflicts).to eq([{ entry_id: 0, reason: "not_found" }])
      expect(InvoiceLineItem.where(invoice_id: invoice.id)).to be_empty
    end
  end

  context "more tests 4", type: :model, committed_data: true, owner_state: "timekeeping" do
    it "refuses linked_timesheet_entry_ids [0] as not_found in the timekeeping state without sending a prepare request or writing a link" do
      invoice = create(:invoice)
      line_item = build(:invoice_line_item, invoice:, timesheet_entry: nil)
      line_item.linked_timesheet_entry_ids = [0]

      expect_owner_state!("timekeeping")
      expect_any_instance_of(Timekeeping::ReservationClient).not_to receive(:prepare)

      refusal = nil
      expect { line_item.save }.to raise_error(Invoices::OperationErrors::Refused) { |error| refusal = error }
      expect(refusal.outcome.conflicts.map { |conflict| conflict.fetch(:reason) }.uniq).to eq(["not_found"])
      expect(InvoiceLineItemTimeEntry.where(timesheet_entry_id: 0)).to be_empty
      expect(InvoiceLineItem.where(invoice_id: invoice.id)).to be_empty
    end
  end

  context "more tests 5" do
    it "in the timekeeping state refuses a linked entry id of 0 as not_found without asking Timekeeping to prepare it", owner_state: "timekeeping" do
      invoice = create(:invoice)
      line = build(:invoice_line_item, invoice:, timesheet_entry: nil)
      line.linked_timesheet_entry_ids = [0]

      # The live service answers a prepare body holding 0 with a 400, which the client reads as retryable;
      # so the id must be refused before any prepare request is sent.
      expect_any_instance_of(Timekeeping::ReservationClient).not_to receive(:prepare)
      links_before = InvoiceLineItemTimeEntry.count
      lines_before = InvoiceLineItem.count

      expect_owner_state!("timekeeping")
      refusal = nil
      expect { line.save }.to raise_error(Invoices::OperationErrors::Refused) { |error| refusal = error }

      expect(refusal.outcome.conflicts.map { |conflict| conflict.fetch(:reason) }.uniq).to eq(["not_found"])
      expect(InvoiceLineItemTimeEntry.count).to eq(links_before)
      expect(InvoiceLineItem.count).to eq(lines_before)
    end
  end

  context "more tests 6" do
    it "in the timekeeping state a second save of a line naming entry 0 is refused as not_found again, never as retryable", owner_state: "timekeeping" do
      invoice = create(:invoice)
      line = build(:invoice_line_item, invoice:, timesheet_entry: nil)
      line.timesheet_entry_id = 0

      expect_any_instance_of(Timekeeping::ReservationClient).not_to receive(:prepare)

      # A caller that retries the same save must get the same final refusal, not PrepareRetryable,
      # because a prepare body holding 0 can never succeed.
      expect_owner_state!("timekeeping")
      reasons = Array.new(2) do
        refusal = nil
        expect { line.save }.to raise_error(Invoices::OperationErrors::Refused) { |error| refusal = error }
        refusal.outcome.conflicts.map { |conflict| conflict.fetch(:reason) }.uniq
      end

      expect(reasons).to eq([["not_found"], ["not_found"]])
      expect(InvoiceLineItem.where(invoice_id: invoice.id, timesheet_entry_id: 0)).to be_empty
    end
  end

  context "more tests 7" do
    it "in the timekeeping state refuses a negative direct entry id as not_found without asking Timekeeping to prepare it", owner_state: "timekeeping" do
      invoice = create(:invoice)
      line = build(:invoice_line_item, invoice:, timesheet_entry: nil)
      line.timesheet_entry_id = -1

      expect_any_instance_of(Timekeeping::ReservationClient).not_to receive(:prepare)
      lines_before = InvoiceLineItem.count

      expect_owner_state!("timekeeping")
      refusal = nil
      expect { line.save }.to raise_error(Invoices::OperationErrors::Refused) { |error| refusal = error }

      expect(refusal.outcome.conflicts).to eq([{ entry_id: -1, reason: "not_found" }])
      expect(InvoiceLineItem.count).to eq(lines_before)
    end
  end
end
