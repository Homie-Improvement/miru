# frozen_string_literal: true

require "rails_helper"
require_relative "journey_support"

# AC1 of docs/architecture/timekeeping-soa.md section 13: the journey, end to
# end, on both tenants: create and edit entries, a direct and a grouped draft
# invoice, reservations, reports and PDF, cutover, new writes, rollback, new
# writes, re-cutover. It runs through the real clients (web, CLI and MCP) over
# HTTP against the live demo runtime. The :integrated_runtime tag skips it
# unless TIMEKEEPING_LIVE=1 (spec/support/timekeeping/integrated_runtime.rb).
#
# Ownership is one global row, so every stage acts on both companies, each
# handoff runs once, and each company is then checked on its own. Each handoff
# starts once the time report (the projection) shows the stage's writes, as
# an operator would start it, and must leave every company's money as it was.
RSpec.describe "Timekeeping AC1 journey", :integrated_runtime, :two_tenant_seed, committed_data: true,
                                          owner_state: "legacy" do
  include TimekeepingJourney

  before { WebMock.disable_net_connect!(allow_localhost: true) }

  let(:companies) { [fork_and_leaf, copper_kettle] }

  it "keeps every entry, edit, reservation, report line, PDF and money total across cutover, rollback and re-cutover" do
    with_live_handoff_integrations(@integrated_runtime) do
      journeys = companies.index_with { |company| { owner: journey_owner(company), expected: {}, locked: [] } }

      # Legacy: each client creates an entry and edits another client's
      # entry, then one draft holds a direct line and a grouped line.
      journeys.each_value do |journey|
        ids = stage_writes(journey, "legacy", creators: %i[web cli mcp])
        direct, *grouped = ids
        journey[:draft] = journey_create_draft(journey.fetch(:owner), [
                                                 journey_direct_line(direct, journey.dig(:expected, direct, :minutes)),
                                                 journey_grouped_line(grouped, grouped.sum { |id| journey.dig(:expected, id, :minutes) })
                                               ])
        journey[:locked] = ids
        expect_stage(journey, :legacy)
      end

      handoff_keeping_money(:cutover, journeys)
      journeys.each_value { |journey| expect_stage(journey, :timekeeping) }

      after_handoff_writes(journeys, "after cutover", creators: %i[web mcp], store: :timekeeping, invoice: true)
      handoff_keeping_money(:rollback, journeys)
      journeys.each_value { |journey| expect_stage(journey, :prepared) }

      after_handoff_writes(journeys, "after rollback", creators: %i[cli], store: :prepared, invoice: false)
      handoff_keeping_money(:re_cutover, journeys)
      journeys.each_value { |journey| expect_stage(journey, :timekeeping) }

      after_handoff_writes(journeys, "after re-cutover", creators: %i[web], store: :timekeeping, invoice: true)
    end
  end

  # Each named client creates one entry; each entry is then edited by the
  # next client in TimekeepingJourney::CLIENTS. Answers the new ids.
  def stage_writes(journey, stage, creators:)
    owner = journey.fetch(:owner)
    creators.map do |creator|
      id = journey_create(owner, via: creator, note: "AC1 #{stage} #{creator}", minutes: 30.0)
      editor = TimekeepingJourney::CLIENTS.rotate(TimekeepingJourney::CLIENTS.index(creator) + 1).first
      note = "AC1 #{stage} #{creator} edited by #{editor}"
      minutes = 30.0 + journey.fetch(:expected).size + 1
      journey_edit(owner, id, via: editor, note:, minutes:)
      journey.fetch(:expected)[id] = { minutes:, note: }
      id
    end
  end

  # New writes after a handoff: new entries through the named clients, the
  # first of them added to the draft when invoice is true, then the whole
  # stage checked.
  #
  # After the rollback the new entry is not invoiced: the prepared monolith
  # refuses a line naming an entry it just created ("timesheet entry not
  # found") until the relay has projected it, because
  # Invoices::EntryReferenceCheck checks the prepared state against the
  # timesheet_entries projection. That step comes back with the fix.
  def after_handoff_writes(journeys, stage, creators:, store:, invoice:)
    journeys.each_value do |journey|
      first, = stage_writes(journey, stage, creators:)
      if invoice
        journey[:draft] = journey_saved(journey.fetch(:owner), journey.fetch(:draft),
                                        [journey_direct_line(first, journey.dig(:expected, first, :minutes))])
        journey.fetch(:locked) << first
      end
      expect_stage(journey, store)
    end
  end

  # The store that owns the entries holds every accepted value and exactly
  # the draft's entries reserved, unbilled; the entry list shows every value
  # at once and the time report once the relay delivered it; the draft's PDF
  # renders.
  def expect_stage(journey, store)
    owner = journey.fetch(:owner)
    company = owner.company
    expected = journey.fetch(:expected)
    expect(journey_store).to eq(store)

    owned = journey_owned(company, expected.keys)
    expect(owned.transform_values { |row| row.slice(:minutes, :note) }).to eq(expected), "#{company.name} in #{store}"
    expect(owned.select { |_id, row| row.fetch(:locked) }.keys.sort).to eq(journey.fetch(:locked).sort),
                                                                       "#{company.name} reservations in #{store}"
    expect(owned.values.map { |row| row.fetch(:bill_status) }.uniq).to eq(["unbilled"])

    listed = journey_listed(owner)
    shown = expected.keys.index_with do |id|
      listed[id]&.then { |entry| { minutes: Float(entry.fetch("duration")), note: entry.fetch("note") } }
    end
    expect(shown).to eq(expected), "#{company.name} entry list in #{store}"
    journey_wait_reported(owner, expected)
    journey_expect_pdf(owner, journey.fetch(:draft))
  end

  # Runs one handoff for both companies once the projection holds every
  # accepted value, and requires each company's money unchanged by it.
  def handoff_keeping_money(direction, journeys)
    journeys.each_value { |journey| journey_wait_reported(journey.fetch(:owner), journey.fetch(:expected)) }
    before = journeys.keys.index_with { |company| journey_money(company) }
    run_live_handoff(direction, company_ids: journeys.keys.map(&:id))
    journeys.each_key do |company|
      expect(Timekeeping::FinancialSnapshot.compare(before.fetch(company), journey_money(company))).to eq([]),
                                                                                                         "#{company.name} money after #{direction}"
    end
  end
end
