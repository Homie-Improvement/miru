# frozen_string_literal: true

require "rails_helper"
require "json"
require "securerandom"

# AC4 of docs/architecture/timekeeping-soa.md section 13, independent
# deployment: "Rebuild and restart Timekeeping while the monolith stays at its
# prior artifact, then the monolith while Timekeeping stays unchanged;
# versions recorded". Each application runs under its own
# `bin/timekeeping-demo up <app>` launcher (:independent_launchers,
# spec/support/timekeeping/integrated_runtime_independent.rb), started from the
# current source, which is what a local rebuild deploys.
#
# Each example puts three kinds of work in flight on both seeded companies
# after a cutover, then stops one application abruptly (KILL, and for
# Timekeeping its database too) and starts it again:
#   - a prepared but uncommitted invoice operation: a save killed after its
#     prepare answered, which leaves a pending intent and a provisional
#     reservation;
#   - unsent outbox rows: entry writes made while Timekeeping's relay is held;
#   - a handoff in progress: a rollback stopped after close_admission.
# It then shows that nothing in flight was lost by the restart, that the
# other application kept its processes and its recorded version, and that
# resuming the handoff settles every item: the crashed operation is aborted
# and its reservations are back as before the save, each queued snapshot
# reaches the projection and none is applied twice, reconciliation is clean,
# and no company's money changed.
#
# The section 12.3 contract suite runs after each restart from
# `bin/timekeeping-demo proof` (TimekeepingDemo::Proof, row AC4), between this
# file's two examples, which it selects by their restarts tag: run inside an
# example, it would empty the databases the example still uses.
RSpec.describe "Timekeeping independent restart", :integrated_runtime, :independent_launchers, :two_tenant_seed,
  committed_data: true, owner_state: "legacy", type: :request do
  include_context "timekeeping live handoff"

  before { WebMock.disable_net_connect!(allow_localhost: true) }

  {
    "timekeeping" => "Timekeeping alone, with its database, while the monolith keeps running",
    "monolith" => "the monolith alone while Timekeeping keeps running"
  }.each do |app, which|
    it "restarts #{which}; work in flight survives the restart and settles once the handoff resumes", restarts: app do
      restart_proof(app.to_sym)
    end
  end

  def restart_proof(app)
    no_wait = ->(_seconds) { raise "a resume must never wait" }
    companies = section_9_3_companies

    with_live_handoff do
      section_9_3_live_context do
        live_handoff_cutover!
        live_handoff_catch_up!

        section_9_3_with_paused_invoice_operations do
          crashed = companies.to_h { |name, company| [name, restart_crash_after_prepare(name, company)] }

          live_handoff_pause_relay
          written = companies.values.flat_map { |company| restart_queue_writes(company) }
          queued = restart_queued_positions(companies.values)
          expect(queued.size).to be >= written.size, "every write made while the relay is held should stay queued"

          money_before = companies.values.to_h { |company| [company.id, TimekeepingLiveHandoff.money(company_id: company.id)] }
          report_root = live_handoff_report_root
          expect do
            Timekeeping::Handoff::Runner.run(direction: :rollback, report_root:, sleeper: no_wait,
                                             observer: TimekeepingHandoffHooks::Interrupt.new(at: :after_close_admission))
          end.to raise_error(TimekeepingHandoffHooks::Interrupted)
          expect(restart_ownership.handoff_step).to eq("close_admission")

          restart = @integrated_runtime.restart!(app)

          expect_fixed_side_unchanged(restart)
          expect_in_flight_kept(crashed, queued, companies)

          # With the relay still held, the resumed run settles, stores the
          # final outbox position P and is refused at freeze. The relay then
          # delivers the queue through P, caught up as an operator would,
          # because a handoff's drain does not wait for a relay pass the
          # runtime's own relay job is already running, and the run resumes
          # to the flip (as in interrupted_handoff_spec.rb).
          expect do
            Timekeeping::Handoff::Runner.run(direction: :rollback, resume: true, report_root:, sleeper: no_wait)
          end.to raise_error(Timekeeping::Handoff::Runner::Refused)
          final_position = restart_ownership.final_outbox_position
          expect(final_position).to be >= queued.max
          receipt_baseline = ActiveRecord::Base.uncached { EntrySnapshotReceipt.maximum(:id) || 0 }
          live_handoff_resume_relay
          live_handoff_catch_up!(through: final_position)
          expect(Timekeeping::Handoff::Runner.run(direction: :rollback, resume: true, report_root:, sleeper: no_wait))
            .to be_nil

          expect_settled(crashed, queued:, written:, receipt_baseline:, companies:)
          expect_clean_reconciliation(report_root, companies.values)
          companies.each do |name, company|
            after = TimekeepingLiveHandoff.money(company_id: company.id)
            expect(Timekeeping::FinancialSnapshot.compare(money_before.fetch(company.id), after)).to eq([]),
              "#{name}: money changed across the #{app} restart"
          end
        end
      end
    end
  end

  # A draft holds one entry; a save that adds a second is killed right after
  # Timekeeping answered its prepare, so the operation is prepared and never
  # committed.
  def restart_crash_after_prepare(name, company)
    employee, project = section_9_3_employee_and_project(company)
    held = section_9_3_fresh_entry(company:, employee:, project:, note: "Held by the draft across the restart")
    added = section_9_3_fresh_entry(company:, employee:, project:, note: "Added by the save the restart finds prepared")
    draft = section_9_3_draft_holding(company:, project:, entries: [held])
    baseline = section_9_3_reservations(company, [held, added])
    section_9_3_crash_at_checkpoint(company_id: company.id, invoice_id: draft.id) do |checkpoint|
      allow(Invoices::ReservationAdapters).to receive(:for).and_wrap_original do |original, *args|
        section_9_3_after_prepare(original.call(*args)) { |outcome| checkpoint.call if outcome.state == "prepared" }
      end
      Invoice.find(draft.id).update!(invoice_line_items_attributes: [section_9_3_line(added)])
    end
    intent = section_9_3_latest_intent(company, draft)
    expect(intent&.state).to eq("pending"), "#{name}: the crashed save's intent is #{intent&.state.inspect}"
    { company:, held:, added:, draft:, baseline:, intent: }
  end

  # Two entry creates per company through the monolith's web API, the way a
  # user makes them; with the relay held, their snapshots stay in
  # Timekeeping's outbox. Answers [entry id, note] of each.
  def restart_queue_writes(company)
    owner = User.with_role(:owner, company).order(:id).find { |user| user.token.present? } ||
            raise("#{company.name} has no seeded owner with an API token")
    project = company.projects.kept.order(:id).first
    2.times.map do |index|
      note = "Queued across the restart #{index} #{SecureRandom.hex(4)}"
      reply = LiveHandoff.send_request(@integrated_runtime.monolith_url, {
        method: "POST", path: "/api/v1/timesheet_entry",
        headers: { "X-Auth-Email" => owner.email, "X-Auth-Token" => owner.token,
                   "Idempotency-Key" => "restart-#{SecureRandom.hex(8)}" },
        body: { "project_id" => project.id,
                "timesheet_entry" => { "duration" => 30.0, "note" => note, "work_date" => Date.current.iso8601 } }
      })
      expect(reply.status).to eq(200), "#{company.name}: queued create answered #{reply.status}: #{reply.body.to_s[0, 600]}"
      [JSON.parse(reply.body).fetch("entry").fetch("id"), note]
    end
  end

  def restart_queued_positions(companies)
    TimekeepingLiveHandoff.with_timekeeping_database do |connection|
      companies.flat_map { |company| TimekeepingLiveHandoff.queued_positions(connection, company_id: company.id) }
    end
  end

  def restart_ownership
    TimekeepingOwnership.uncached { TimekeepingOwnership.find(TimekeepingOwnership::SINGLETON_ID) }
  end

  # "Rebuild and restart Timekeeping while the monolith stays at its prior
  # artifact, then the monolith while Timekeeping stays unchanged; versions recorded"
  def expect_fixed_side_unchanged(restart)
    fixed = restart.fixed_app
    expect(restart.fixed_groups_before.size).to be > 1, "#{fixed}: no started process was found"
    expect(restart.fixed_groups_after).to eq(restart.fixed_groups_before),
      "#{fixed} was redeployed while #{restart.app} restarted"
    expect(restart.versions_before.fetch(fixed)).to be_present, "#{fixed}: no recorded version before the restart"
    expect(restart.versions_after.fetch(fixed)).to eq(restart.versions_before.fetch(fixed)),
      "#{fixed}: its recorded version changed while #{restart.app} restarted"
    expect(restart.versions_after.fetch(restart.app)&.keys).to eq([restart.app.to_s])
    expect(restart.restarted_version_rewritten).to be(true), "#{restart.app}: the restart recorded no new version"
    expect(restart.restarted_groups_after & restart.restarted_groups_before).to eq([]),
      "#{restart.app}: a process survived its restart"
  end

  def expect_in_flight_kept(crashed, queued, companies)
    crashed.each do |name, item|
      expect(section_9_3_latest_intent(item[:company], item[:draft])&.state).to eq("pending"), name
      prepared = section_9_3_reservations(item[:company], [item[:added]])
      expect(prepared.map { |row| row.fetch(:state) }).to eq(["provisional"]),
        "#{name}: the prepared reservation did not survive the restart; saw #{prepared.inspect}"
    end
    expect(restart_queued_positions(companies.values)).to match_array(queued)
    expect(restart_ownership.handoff_step).to eq("close_admission")
  end

  def expect_settled(crashed, queued:, written:, receipt_baseline:, companies:)
    ownership = restart_ownership
    expect(ownership.owner).to eq("monolith")
    expect(ownership.handoff_step).to be_nil

    crashed.each do |name, item|
      intent = section_9_3_latest_intent(item[:company], item[:draft])
      expect(intent&.state).to eq("failed"), "#{name}: the crashed intent is #{intent&.state.inspect}"
      expect(section_9_3_operation_state(item[:company], item[:draft], item[:intent].operation_id)).to eq("aborted"), name
      expect(section_9_3_reservations(item[:company], [item[:held], item[:added]])).to eq(item[:baseline]),
        "#{name}: reservations after the resumed handoff differ from before the crashed save"
    end

    expect(restart_queued_positions(companies.values)).to eq([])
    receipts = ActiveRecord::Base.uncached { EntrySnapshotReceipt.where("id > ?", receipt_baseline).order(:id).to_a }
    applied = TimekeepingLiveHandoff.applied_since(receipts, baseline_id: receipt_baseline)
    expect(applied.fetch(:ignored)).to eq(0), "a queued snapshot was delivered twice: #{applied.inspect}"
    expect(applied.fetch(:applied)).to be >= queued.size
    written.each do |entry_id, note|
      row = TimesheetEntry.uncached { TimesheetEntry.unscoped.find_by(id: entry_id) }
      expect(row&.note).to eq(note), "entry #{entry_id} did not reach the projection"
    end
  end

  def expect_clean_reconciliation(report_root, companies)
    reports = Dir.glob(report_root.join("generation-*", "reconciliation.json").to_s)
    expect(reports.size).to eq(1)
    report = JSON.parse(File.read(reports.first))
    expect(LiveHandoff.reconciliation_failures(report, company_ids: companies.map(&:id))).to eq([])
  end
end
