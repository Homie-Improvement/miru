# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::TimesheetEntry#update parity across owner states", type: :request do
  it "update parity: a stale If-Match after a second writer answers 409 version_conflict and keeps the second writer's note in the legacy and rollback owners", committed_data: true do
    %w[legacy rollback].each do |state|
      TimekeepingOwnerState.apply!(state)
      company = create(:company)
      user = create(:user, current_workspace_id: company.id)
      create(:employment, company:, user:)
      user.add_role(:admin, company)
      project = create(:project, billable: true, client: create(:client, company:))
      entry_id = arrange_owned_entries([{ company:, user:, project:, duration: 30, note: "first" }], state:).first
      expect_owner_state!(state)

      patch_entry = lambda do |note, headers = {}|
        send_request :patch, api_v1_timesheet_entry_path(entry_id), params: {
          project_id: project.id,
          timesheet_entry: { duration: 30, work_date: Date.current.iso8601, note:, bill_status: :unbilled }
        }, headers: auth_headers(user).merge(headers)
      end

      patch_entry.call("second writer")
      expect(response).to have_http_status(:ok)

      # "After cutover, an update carrying a stale `If-Match` answers 409 with reason `version_conflict` and stores nothing; the request's `If-Match` (not a freshly read version) reaches the owner."
      # "One parity check runs the same update cases before cutover, after cutover and after rollback, and expects the same answers in all three; it runs in CI."
      patch_entry.call("stale writer", "If-Match" => "1")

      expect(response).to have_http_status(:conflict), "owner state #{state}"
      expect(response.parsed_body["reason"]).to eq("version_conflict")
      expect(owned_entry(entry_id, state:).fetch("note")).to eq("second writer")
    end
  end
end

RSpec.describe "Api::V1::TimesheetEntry#update parity across owner states", type: :request do
  it "update parity: an over-bound duration and an unbilled move to a non-billable project answer the legacy 422 and store nothing in the legacy and rollback owners", committed_data: true do
    %w[legacy rollback].each do |state|
      TimekeepingOwnerState.apply!(state)
      company = create(:company)
      user = create(:user, current_workspace_id: company.id)
      create(:employment, company:, user:)
      user.add_role(:admin, company)
      client = create(:client, company:)
      billable = create(:project, billable: true, client:)
      non_billable = create(:project, billable: false, client:)
      entry_id = arrange_owned_entries(
        [{ company:, user:, project: billable, duration: 30, note: "kept", bill_status: "unbilled" }], state:
      ).first
      expect_owner_state!(state)
      before = owned_entry(entry_id, state:)

      # "After cutover, the duration bound and the billable-project rule refuse the same updates with the same 422 answers as before cutover, checked where the owner of the data accepts the write."
      send_request :patch, api_v1_timesheet_entry_path(entry_id), params: {
        project_id: billable.id,
        timesheet_entry: { duration: 6_000_001, work_date: Date.current.iso8601, note: "too long", bill_status: :unbilled }
      }, headers: auth_headers(user)

      expect(response).to have_http_status(:unprocessable_entity), "owner state #{state}"
      expect(response.parsed_body["errors"]).to eq("Duration must be less than or equal to 6000000")

      send_request :patch, api_v1_timesheet_entry_path(entry_id), params: {
        project_id: non_billable.id,
        timesheet_entry: { duration: 30, work_date: Date.current.iso8601, note: "moved", bill_status: :unbilled }
      }, headers: auth_headers(user)

      expect(response).to have_http_status(:unprocessable_entity), "owner state #{state}"
      expect(response.parsed_body["errors"]).to eq(I18n.t("errors.validate_billable_project"))

      after = owned_entry(entry_id, state:)
      expect(after.slice("duration", "note", "project_id", "bill_status"))
        .to eq(before.slice("duration", "note", "project_id", "bill_status"))
    end
  end
end

RSpec.describe "Api::V1::TimesheetEntry#update parity in the rollback owner state", type: :request, committed_data: true, owner_state: "rollback" do
  # "One parity check runs the same update cases before cutover, after cutover and after rollback, and expects the same answers in all three; it runs in CI."
  it "parity rollback: a duration of 6000001 answers the legacy 422 message and keeps the stored entry" do
    company = create(:company)
    user = create(:user, current_workspace_id: company.id)
    create(:employment, company:, user:)
    user.add_role(:admin, company)
    project = create(:project, billable: true, client: create(:client, company:))
    entry_id = arrange_owned_entries(
      [{ company:, user:, project:, work_date: Date.current, duration: 30, note: "before", bill_status: "unbilled" }],
      state: "rollback"
    ).first
    expect_owner_state!("rollback")
    sign_in user

    send_request :patch, api_v1_timesheet_entry_path(entry_id), params: {
      project_id: project.id,
      timesheet_entry: { duration: 6_000_001, work_date: Date.current, note: "too long", bill_status: :unbilled }
    }, headers: auth_headers(user)

    expect(response).to have_http_status(:unprocessable_entity)
    expect(json_response["errors"]).to eq("Duration must be less than or equal to 6000000")
    expect(owned_entry(entry_id, state: "rollback")).to include("duration" => 30.0, "note" => "before")
  end
end

RSpec.describe "Api::V1::TimesheetEntry#update parity in the timekeeping owner state", type: :request, owner_state: "timekeeping" do
  # "After cutover, the duration bound and the billable-project rule refuse the same updates with the same 422 answers as before cutover, checked where the owner of the data accepts the write."
  it "parity timekeeping: a duration of 6000001 answers the legacy 422 message and keeps the stored entry" do
    company = create(:company)
    user = create(:user, current_workspace_id: company.id)
    create(:employment, company:, user:)
    user.add_role(:admin, company)
    project = create(:project, billable: true, client: create(:client, company:))
    fake = forwarded_timekeeping_fake
    arrange_forwarded_timekeeping(fake, company:, users: { user => "admin" }, project:)
    entry_id = fake.add_entry(company_id: company.id, user_id: user.id, project_id: project.id,
                              work_date: Date.current.iso8601, duration: 30.0, note: "before",
                              bill_status: "unbilled").fetch("id")
    sign_in user

    with_forwarded_timekeeping_env do
      send_request :patch, api_v1_timesheet_entry_path(entry_id), params: {
        project_id: project.id,
        timesheet_entry: { duration: 6_000_001, work_date: Date.current, note: "too long", bill_status: :unbilled }
      }, headers: auth_headers(user)
    end

    expect(response).to have_http_status(:unprocessable_entity)
    expect(json_response["errors"]).to eq("Duration must be less than or equal to 6000000")
    expect(fake.stored_entry(entry_id)).to include("duration" => 30.0, "note" => "before")
  end
end

RSpec.describe "Api::V1::TimesheetEntry#update billable-project parity in the timekeeping owner state", type: :request, owner_state: "timekeeping" do
  # "`bill_status` "unbilled" on an entry of a non-billable project: before cutover 422 "You can't create an unbilled entry for non-billable projects"; after cutover 200, stored."
  it "parity timekeeping: unbilled on a non-billable project answers the legacy billable-project 422" do
    company = create(:company)
    user = create(:user, current_workspace_id: company.id)
    create(:employment, company:, user:)
    user.add_role(:admin, company)
    project = create(:project, billable: false, client: create(:client, company:))
    fake = forwarded_timekeeping_fake
    arrange_forwarded_timekeeping(fake, company:, users: { user => "admin" }, project:)
    entry_id = fake.add_entry(company_id: company.id, user_id: user.id, project_id: project.id,
                              work_date: Date.current.iso8601, duration: 30.0, note: "before",
                              bill_status: "non_billable").fetch("id")
    sign_in user

    with_forwarded_timekeeping_env do
      send_request :patch, api_v1_timesheet_entry_path(entry_id), params: {
        project_id: project.id,
        timesheet_entry: { duration: 30, work_date: Date.current, note: "now unbilled", bill_status: :unbilled }
      }, headers: auth_headers(user)
    end

    expect(response).to have_http_status(:unprocessable_entity)
    expect(json_response["errors"]).to eq(I18n.t("errors.validate_billable_project"))
    expect(fake.stored_entry(entry_id)).to include("bill_status" => "non_billable", "note" => "before")
  end
end

RSpec.describe "Api::V1::TimesheetEntry#update billable-project parity in the rollback owner state", type: :request, committed_data: true, owner_state: "rollback" do
  # "One parity check runs the same update cases before cutover, after cutover and after rollback, and expects the same answers in all three; it runs in CI."
  it "parity rollback: unbilled on a non-billable project answers the legacy billable-project 422" do
    company = create(:company)
    user = create(:user, current_workspace_id: company.id)
    create(:employment, company:, user:)
    user.add_role(:admin, company)
    project = create(:project, billable: false, client: create(:client, company:))
    entry_id = arrange_owned_entries(
      [{ company:, user:, project:, work_date: Date.current, duration: 30, note: "before", bill_status: "non_billable" }],
      state: "rollback"
    ).first
    sign_in user

    send_request :patch, api_v1_timesheet_entry_path(entry_id), params: {
      project_id: project.id,
      timesheet_entry: { duration: 30, work_date: Date.current, note: "now unbilled", bill_status: :unbilled }
    }, headers: auth_headers(user)

    expect(response).to have_http_status(:unprocessable_entity)
    expect(json_response["errors"]).to eq(I18n.t("errors.validate_billable_project"))
    expect(owned_entry(entry_id, state: "rollback")).to include("bill_status" => "non_billable", "note" => "before")
  end
end

RSpec.describe "Api::V1::TimesheetEntry#update If-Match parity in the timekeeping owner state", type: :request, owner_state: "timekeeping" do
  # "After cutover, an update carrying a stale `If-Match` answers 409 with reason `version_conflict` and stores nothing; the request's `If-Match` (not a freshly read version) reaches the owner."
  it "parity timekeeping: a stale If-Match answers 409 version_conflict and keeps the second writer's note" do
    company = create(:company)
    user = create(:user, current_workspace_id: company.id)
    create(:employment, company:, user:)
    user.add_role(:admin, company)
    project = create(:project, billable: true, client: create(:client, company:))
    fake = forwarded_timekeeping_fake
    arrange_forwarded_timekeeping(fake, company:, users: { user => "admin" }, project:)
    entry_id = fake.add_entry(company_id: company.id, user_id: user.id, project_id: project.id,
                              work_date: Date.current.iso8601, duration: 30.0, note: "first",
                              bill_status: "unbilled").fetch("id")
    expect(fake.stored_entry(entry_id)["version"]).to eq(1)
    sign_in user
    patch_note = lambda do |note, headers|
      send_request :patch, api_v1_timesheet_entry_path(entry_id), params: {
        project_id: project.id,
        timesheet_entry: { duration: 30, work_date: Date.current, note:, bill_status: :unbilled }
      }, headers:
    end

    with_forwarded_timekeeping_env do
      patch_note.call("second writer", auth_headers(user))
      expect(response).to have_http_status(:ok)
      expect(fake.stored_entry(entry_id)["version"]).to eq(2)

      patch_note.call("stale writer", auth_headers(user).merge("If-Match" => "1"))
    end

    expect(response).to have_http_status(:conflict)
    expect(json_response["reason"]).to eq("version_conflict")
    expect(json_response["errors"]).to eq(I18n.t("errors.entry_version_conflict"))
    expect(fake.stored_entry(entry_id)).to include("note" => "second writer", "version" => 2)
    sent = fake.requests.select { |request| request[:method] == "PATCH" }.last
    expect(sent[:headers].find { |key, _value| key.to_s.casecmp?("If-Match") }&.last).to eq("1")
  end
end

RSpec.describe "Api::V1::TimesheetEntry#update If-Match parity in the legacy owner state", type: :request, committed_data: true, owner_state: "legacy" do
  # "One parity check runs the same update cases before cutover, after cutover and after rollback, and expects the same answers in all three; it runs in CI."
  it "parity legacy: a stale If-Match answers 409 version_conflict and keeps the second writer's note" do
    company = create(:company)
    user = create(:user, current_workspace_id: company.id)
    create(:employment, company:, user:)
    user.add_role(:admin, company)
    project = create(:project, billable: true, client: create(:client, company:))
    entry_id = arrange_owned_entries(
      [{ company:, user:, project:, work_date: Date.current, duration: 30, note: "first", bill_status: "unbilled" }],
      state: "legacy"
    ).first
    sign_in user
    patch_note = lambda do |note, headers|
      send_request :patch, api_v1_timesheet_entry_path(entry_id), params: {
        project_id: project.id,
        timesheet_entry: { duration: 30, work_date: Date.current, note:, bill_status: :unbilled }
      }, headers:
    end

    patch_note.call("second writer", auth_headers(user))
    expect(response).to have_http_status(:ok)

    patch_note.call("stale writer", auth_headers(user).merge("If-Match" => "1"))

    expect(response).to have_http_status(:conflict)
    expect(json_response["reason"]).to eq("version_conflict")
    expect(owned_entry(entry_id, state: "legacy")).to include("note" => "second writer")
  end
end

# One table of update cases, run through PATCH /api/v1/timesheet_entry/:id in
# every owner state. Each case expects one answer and one stored row, whatever
# store owns the entry, so a rule missing from any owner fails its own state.
RSpec.describe "Api::V1::TimesheetEntry#update rule parity table", type: :request do
  stale_if_match = { "If-Match" => "1" }

  # stored: the arranged entry; request: the PATCH; earlier_note: a write by a
  # second writer, sent first with no If-Match; answer: the status and the
  # rendered message or reason; kept: the stored fields after the PATCH.
  rule_parity_cases = [
    {
      name: "a stale If-Match after a second writer answers 409 version_conflict and keeps that writer's note",
      stored: { project: :billable, bill_status: "unbilled" },
      earlier_note: "second writer",
      request: { project: :billable, duration: 30, bill_status: :unbilled, note: "stale writer", headers: stale_if_match },
      answer: { status: 409, reason: "version_conflict", errors: -> { I18n.t("errors.entry_version_conflict") } },
      kept: { "note" => "second writer", "duration" => 30.0 }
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
        end
      end
    end
  end
end
