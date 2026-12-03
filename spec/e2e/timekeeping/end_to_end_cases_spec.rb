# frozen_string_literal: true

require "rails_helper"
require_relative "journey_support"

# The section 12.5 end-to-end cases of docs/architecture/timekeeping-soa.md,
# run locally with both applications through the real clients, on both
# seeded tenants. The :integrated_runtime tag skips the example unless
# TIMEKEEPING_LIVE=1 (spec/support/timekeeping/integrated_runtime.rb).
#
# The L2 and L4 cases need drafts opened before the first cutover, so the one
# example arranges those and the employee's entries in the legacy owner
# state, records how the legacy store refuses the employee today, cuts over
# once, and then runs every case against Timekeeping for each company. It
# then rolls back and checks the employee's refusals again against the
# prepared monolith, the other owner a refusal comes from.
RSpec.describe "Timekeeping end-to-end cases (section 12.5)", :integrated_runtime, :two_tenant_seed,
               committed_data: true, owner_state: "legacy" do
  include TimekeepingJourney

  before { WebMock.disable_net_connect!(allow_localhost: true) }

  let(:companies) { [fork_and_leaf, copper_kettle] }

  it "passes the 12.5 cases on both tenants after the first cutover, including L2 and L4 for drafts opened before it" do
    with_live_handoff_integrations(@integrated_runtime) do
      arranged = companies.index_with { |company| arrange_before_cutover(company) }

      arranged.each_value do |case_set|
        owner = case_set.fetch(:owner)
        expect(journey_locked_ids(owner.company, case_set.fetch(:l2_entries) + case_set.fetch(:l4_entries)))
          .to eq((case_set.fetch(:l2_entries) + case_set.fetch(:l4_entries)).sort)
      end

      run_live_handoff(:cutover, company_ids: companies.map(&:id))
      expect(journey_store).to eq(:timekeeping)

      arranged.each do |company, case_set|
        owner = case_set.fetch(:owner)
        expect_clients_write_and_show(owner)
        expect_draft_saved_sent_locked_unbilled(owner)
        expect_l2_discard_unlocks(owner, case_set)
        expect_l4_line_removal_unlocks(owner, case_set)
        expect_employee_refused_as_today(company, case_set)
      end

      journey_wait_relay_drained
      run_live_handoff(:rollback, company_ids: companies.map(&:id))
      expect(journey_store).to eq(:prepared)
      arranged.each { |company, case_set| expect_employee_refused_as_today(company, case_set) }
    end
  end

  # Before the first cutover: a draft over two entries for L2, a draft with
  # one direct line per entry for L4, and the employee's entries: one the
  # owner puts on a draft so it is locked, and one older than the edit window.
  # The legacy store's refusals of the employee's two edits are recorded, as
  # the behaviour 12.5 says must hold "as today".
  def arrange_before_cutover(company)
    owner = journey_owner(company)
    employee = journey_employee(company)
    l2_entries = Array.new(2) { |n| journey_create(owner, via: :web, note: "L2 #{n}", minutes: 60.0) }
    l4_entries = Array.new(2) { |n| journey_create(owner, via: :web, note: "L4 #{n}", minutes: 60.0) }
    l2_draft = journey_create_draft(owner, [journey_grouped_line(l2_entries, 120.0)])
    l4_draft = journey_create_draft(owner, l4_entries.map { |id| journey_direct_line(id, 60.0) })

    locked = create(:timesheet_entry, user: employee.user, project: employee.project, bill_status: :unbilled,
                                      locked: false, duration: 60, work_date: Date.current, note: "employee locked")
    stale = create(:timesheet_entry, user: employee.user, project: employee.project, bill_status: :unbilled, locked: false,
                                     duration: 60, work_date: Date.current - (company.timesheet_edit_days + 5).days,
                                     note: "employee stale")
    journey_create_draft(owner, [journey_direct_line(locked.id, 60.0)])
    expect(journey_locked_ids(company, [locked.id, stale.id])).to eq([locked.id])

    today = { locked: employee_edit_refusal(employee, locked), stale: employee_edit_refusal(employee, stale) }
    expect(today.fetch(:locked)).to eq([422, { "errors" => TimesheetEntry::LOCKED_EDIT_MESSAGE }])
    expect(today.fetch(:stale)).to eq([403, { "errors" => I18n.t("pundit.default") }])

    { owner:, employee:, l2_entries:, l4_entries:, l2_draft:, l4_draft:,
      employee_entries: { locked: locked.id, stale: stale.id }, today:,
      employee_values: journey_owned(company, [locked.id, stale.id]) }
  end

  # Answers [status, parsed body] of the employee's web edit of the entry.
  def employee_edit_refusal(employee, entry)
    status, body = journey_write(employee, :update, via: :web, entry_id: entry.id, note: "employee edit",
                                                    minutes: 90.0, work_date: entry.work_date)
    [status, body]
  end

  # Create, edit and delete from the web app, the CLI and an MCP tool: each
  # client creates one entry and edits the entry another client created; the
  # entry list shows every change at once, and the time report, which reads
  # the projection, once the relay delivered it. Each client then deletes its
  # entry and both stop showing it.
  def expect_clients_write_and_show(owner)
    created = TimekeepingJourney::CLIENTS.index_with do |via|
      journey_create(owner, via:, note: "12.5 #{via} created", minutes: 30.0)
    end
    expected = created.to_h { |via, id| [id, { minutes: 30.0, note: "12.5 #{via} created" }] }
    expect_listed(owner, expected)
    journey_wait_reported(owner, expected)

    created.each_with_index do |(creator, id), index|
      editor = TimekeepingJourney::CLIENTS.rotate(1)[index]
      note = "12.5 #{creator} edited by #{editor}"
      journey_edit(owner, id, via: editor, note:, minutes: 45.0)
      expected[id] = { minutes: 45.0, note: }
    end
    expect_listed(owner, expected)
    journey_wait_reported(owner, expected)

    created.each { |via, id| journey_delete(owner, id, via:) }
    listed = journey_listed(owner)
    expect(created.values.select { |id| listed.key?(id) }).to eq([]), "#{owner.company.name}: deleted entries still listed"
    journey_wait_reported(owner, {}, absent: created.values)
  end

  def expect_listed(owner, expected)
    listed = journey_listed(owner)
    expected.each do |id, values|
      expect(listed[id]).not_to be_nil, "#{owner.company.name}: entry #{id} not in the entry list"
      expect([Float(listed[id].fetch("duration")), listed[id].fetch("note")])
        .to eq([values.fetch(:minutes), values.fetch(:note)]), "#{owner.company.name}: entry #{id} listed wrong"
    end
  end

  # L6: a draft from entries, saved twice, one entry removed and re-added,
  # then sent: its entries show locked as today and stay unbilled. Then an
  # entry on that kept invoice put on a second invoice by explicit id is
  # refused (deliberate fix), and discarding the sent invoice keeps its
  # entries locked (L3).
  def expect_draft_saved_sent_locked_unbilled(owner)
    company = owner.company
    entries = Array.new(2) { |n| journey_create(owner, via: :web, note: "L6 #{n}", minutes: 60.0) }
    draft = journey_create_draft(owner, entries.map { |id| journey_direct_line(id, 60.0) })
    draft = journey_saved(owner, draft, [], "reference" => "first save")
    draft = journey_saved(owner, draft, [], "reference" => "second save")
    expect(journey_locked_ids(company, entries)).to eq(entries.sort)

    draft = journey_saved(owner, draft, [journey_removed_line(journey_line_for(draft, entries.last))])
    expect(journey_locked_ids(company, entries)).to eq([entries.first])
    draft = journey_saved(owner, draft, [journey_direct_line(entries.last, 60.0)])
    expect(journey_locked_ids(company, entries)).to eq(entries.sort)

    journey_send(owner, draft)
    owned = journey_owned(company, entries)
    expect(owned.values.map { |row| [row.fetch(:locked), row.fetch(:bill_status)] }).to all(eq([true, "unbilled"])),
                                                                                          "#{company.name}: L6 after send #{owned}"

    reply = journey_post_draft(owner, [journey_direct_line(entries.first, 60.0)])
    expect(reply.status).to eq(422), "#{company.name}: second invoice on a kept invoice's entry answered #{reply.status}"
    expect(journey_json(reply)).to eq("errors" => TimekeepingJourney::ON_ANOTHER_INVOICE)

    journey_discard(owner, draft)
    expect(journey_locked_ids(company, entries)).to eq(entries.sort), "#{company.name}: L3 discarded sent invoice unlocked"
  end

  # L2 fix: the draft opened before the cutover, whose entries the old
  # callback locked, is discarded after it, and its entries are unlocked.
  def expect_l2_discard_unlocks(owner, case_set)
    journey_discard(owner, case_set.fetch(:l2_draft))
    expect(journey_locked_ids(owner.company, case_set.fetch(:l2_entries))).to eq([]), "#{owner.company.name}: L2"
  end

  # L4 fix: removing one line item of that kind of draft unlocks only the
  # entry the removed line referenced.
  def expect_l4_line_removal_unlocks(owner, case_set)
    removed, kept = case_set.fetch(:l4_entries)
    draft = case_set.fetch(:l4_draft)
    journey_saved(owner, draft, [journey_removed_line(journey_line_for(draft, removed))])
    expect(journey_locked_ids(owner.company, [removed, kept])).to eq([kept]), "#{owner.company.name}: L4"
  end

  # The employee's edits of the locked entry and of the entry outside the
  # edit window are refused exactly as the legacy store refused them, and
  # change nothing.
  def expect_employee_refused_as_today(company, case_set)
    employee = case_set.fetch(:employee)
    case_set.fetch(:employee_entries).each do |kind, id|
      entry = TimesheetEntry.unscoped.find(id)
      expect(employee_edit_refusal(employee, entry)).to eq(case_set.fetch(:today).fetch(kind)),
                                                        "#{company.name}: employee #{kind} edit not refused as today"
    end
    expect(journey_owned(company, case_set.fetch(:employee_entries).values)).to eq(case_set.fetch(:employee_values))
  end
end
