# frozen_string_literal: true

require "rails_helper"

# One table of update cases, run through PATCH /api/v1/timesheet_entry/:id in
# every owner state. Each case expects one answer and one stored row, whatever
# store owns the entry, so a rule missing from any owner fails its own state.
RSpec.describe "Api::V1::TimesheetEntry#update rule parity table", type: :request do
  stale_if_match = { "If-Match" => "1" }

  # stored: the arranged entry; request: the PATCH; earlier_note: a write by a
  # second writer, sent first with no If-Match; answer: the status and the
  # rendered message or reason; kept: the stored fields after the PATCH;
  # forwarded: in the timekeeping state, the If-Match the owner received and
  # the version it still holds.
  rule_parity_cases = [
    {
      name: "a stale If-Match after a second writer answers 409 version_conflict and keeps that writer's note",
      stored: { project: :billable, bill_status: "unbilled" },
      earlier_note: "second writer",
      request: { project: :billable, duration: 30, bill_status: :unbilled, note: "stale writer", headers: stale_if_match },
      answer: { status: 409, reason: "version_conflict", errors: -> { I18n.t("errors.entry_version_conflict") } },
      kept: { "note" => "second writer", "duration" => 30.0 },
      forwarded: { if_match: "1", version: 2 }
    },
    {
      name: "a duration of 6000001 answers the legacy 422 and keeps the stored duration",
      stored: { project: :billable, bill_status: "unbilled" },
      request: { project: :billable, duration: 6_000_001, bill_status: :unbilled, note: "too long" },
      answer: { status: 422, errors: -> { "Duration must be less than or equal to 6000000" } },
      kept: { "note" => "before", "duration" => 30.0 }
    },
    {
      name: "a duration of exactly 6000000 is stored",
      stored: { project: :billable, bill_status: "unbilled" },
      request: { project: :billable, duration: 6_000_000, bill_status: :unbilled, note: "at the bound" },
      answer: { status: 200 },
      kept: { "note" => "at the bound", "duration" => 6_000_000.0 }
    },
    {
      name: "unbilled on a non-billable project answers the legacy billable-project 422",
      stored: { project: :non_billable, bill_status: "non_billable" },
      request: { project: :non_billable, duration: 30, bill_status: :unbilled, note: "now unbilled" },
      answer: { status: 422, errors: -> { I18n.t("errors.validate_billable_project") } },
      kept: { "note" => "before", "bill_status" => "non_billable" }
    },
    {
      name: "a stored unbilled entry moved to a non-billable project answers the legacy billable-project 422",
      stored: { project: :billable, bill_status: "unbilled" },
      request: { project: :non_billable, duration: 30, note: "moved" },
      answer: { status: 422, errors: -> { I18n.t("errors.validate_billable_project") } },
      kept: { "note" => "before", "bill_status" => "unbilled", "project_id" => :billable }
    },
    {
      name: "with no If-Match the last write wins",
      stored: { project: :billable, bill_status: "unbilled" },
      earlier_note: "second writer",
      request: { project: :billable, duration: 30, bill_status: :unbilled, note: "last writer" },
      answer: { status: 200 },
      kept: { "note" => "last writer" }
    }
  ]

  # Legacy and rollback owners write the monolith database, so their rows are
  # committed; the timekeeping owner is the forwarding fake.
  {
    "legacy" => { committed_data: true },
    "timekeeping" => {},
    "rollback" => { committed_data: true }
  }.each do |state, metadata|
    describe "in the #{state} owner state", owner_state: state, **metadata do
      let(:parity_company) { create(:company) }
      let(:parity_user) { create(:user, current_workspace_id: parity_company.id) }
      let(:parity_client) { create(:client, company: parity_company) }
      let(:parity_projects) do
        { billable: create(:project, billable: true, client: parity_client),
          non_billable: create(:project, billable: false, client: parity_client) }
      end
      # A second company whose projects carry the opposite billable flags, so
      # a project lookup that crossed companies would change an answer.
      let(:other_company_projects) do
        other_client = create(:client, company: create(:company))
        [create(:project, billable: false, client: other_client), create(:project, billable: true, client: other_client)]
      end
      let(:parity_fake) { forwarded_timekeeping_fake if state == "timekeeping" }

      before do
        create(:employment, company: parity_company, user: parity_user)
        parity_user.add_role(:admin, parity_company)
        other_company_projects
        next unless parity_fake

        arrange_forwarded_timekeeping(parity_fake, company: parity_company, users: { parity_user => "admin" },
                                                   project: parity_projects.fetch(:billable), owner_state: state)
        (parity_projects.values + other_company_projects).each do |project|
          parity_fake.register_project(id: project.id, company_id: project.client.company_id, billable: project.billable)
        end
      end

      def arrange_parity_entry(state, project, bill_status)
        if parity_fake
          return parity_fake.add_entry(company_id: parity_company.id, user_id: parity_user.id, project_id: project.id,
                                       work_date: Date.current.iso8601, duration: 30.0, note: "before",
                                       bill_status:).fetch("id")
        end

        arrange_owned_entries([{ company: parity_company, user: parity_user, project:, work_date: Date.current,
                                 duration: 30, note: "before", bill_status: }], state:).first
      end

      def stored_parity_entry(state, entry_id)
        parity_fake ? parity_fake.stored_entry(entry_id) : owned_entry(entry_id, state:)
      end

      def patch_parity_entry(entry_id, project:, note:, duration: 30, bill_status: nil, headers: {})
        fields = { duration:, work_date: Date.current, note:, bill_status: }.compact
        send_parity = lambda do
          send_request :patch, api_v1_timesheet_entry_path(entry_id), params: {
            project_id: project.id, timesheet_entry: fields
          }, headers: auth_headers(parity_user).merge(headers)
        end
        parity_fake ? with_forwarded_timekeeping_env(&send_parity) : send_parity.call
      end

      # The If-Match header of the last PATCH the forwarding fake received.
      def forwarded_parity_if_match
        sent = parity_fake.requests.select { |request| request[:method] == "PATCH" }.last
        sent[:headers].find { |key, _value| key.to_s.casecmp?("If-Match") }&.last
      end

      rule_parity_cases.each do |parity_case|
        it "rule parity #{state}: #{parity_case.fetch(:name)}" do
          stored = parity_case.fetch(:stored)
          entry_id = arrange_parity_entry(state, parity_projects.fetch(stored.fetch(:project)), stored.fetch(:bill_status))
          expect_owner_state!(state)
          sign_in parity_user

          if (earlier_note = parity_case[:earlier_note])
            patch_parity_entry(entry_id, project: parity_projects.fetch(:billable), note: earlier_note,
                                         bill_status: :unbilled)
            expect(response).to have_http_status(:ok)
          end

          request = parity_case.fetch(:request)
          patch_parity_entry(entry_id, **request.except(:project), project: parity_projects.fetch(request.fetch(:project)))

          answer = parity_case.fetch(:answer)
          expect(response.status).to eq(answer.fetch(:status))
          expect(response.parsed_body["reason"]).to eq(answer[:reason]) if answer.key?(:reason)
          expect(response.parsed_body["errors"]).to eq(answer.fetch(:errors).call) if answer.key?(:errors)

          kept = parity_case.fetch(:kept).transform_values do |value|
            value.is_a?(Symbol) ? parity_projects.fetch(value).id : value
          end
          expect(stored_parity_entry(state, entry_id)).to include(kept)

          forwarded = parity_case[:forwarded]
          if parity_fake && forwarded
            expect(forwarded_parity_if_match).to eq(forwarded.fetch(:if_match))
            expect(parity_fake.stored_entry(entry_id)["version"]).to eq(forwarded.fetch(:version))
          end
        end
      end
    end
  end
end

# Before cutover the legacy version column never rises: the first cutover
# loads legacy rows expecting version 0. So the legacy owner refuses an
# If-Match that names a version the entry does not hold, as in the table
# above, but cannot tell a stale client that sends the version it read from
# a current one. This example pins that known limit.
RSpec.describe "Api::V1::TimesheetEntry#update legacy If-Match limit", type: :request, committed_data: true,
                                                                       owner_state: "legacy" do
  it "legacy update parity limit: an If-Match of the stored version 0 after a second writer is saved" do
    company = create(:company)
    user = create(:user, current_workspace_id: company.id)
    create(:employment, company:, user:)
    user.add_role(:admin, company)
    project = create(:project, billable: true, client: create(:client, company:))
    entry_id = arrange_owned_entries(
      [{ company:, user:, project:, work_date: Date.current, duration: 30, note: "first", bill_status: "unbilled" }],
      state: "legacy"
    ).first
    expect_owner_state!("legacy")
    sign_in user
    patch_note = lambda do |note, headers|
      send_request :patch, api_v1_timesheet_entry_path(entry_id), params: {
        project_id: project.id,
        timesheet_entry: { duration: 30, work_date: Date.current, note:, bill_status: :unbilled }
      }, headers: auth_headers(user).merge(headers)
    end

    patch_note.call("second writer", {})
    expect(response).to have_http_status(:ok)

    patch_note.call("client that read version 0", "If-Match" => "0")

    expect(response).to have_http_status(:ok)
    expect(owned_entry(entry_id, state: "legacy")).to include("note" => "client that read version 0", "version" => 0)
  end
end
