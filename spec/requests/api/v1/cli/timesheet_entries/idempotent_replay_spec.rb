# frozen_string_literal: true

require "rails_helper"

# The legacy store owns the entries here, so these retries are answered from
# the legacy receipts the CLI writes under its own actor kind and :actor scope.
RSpec.describe "Api::V1::Cli::TimesheetEntries legacy replay by Idempotency-Key", type: :request do
  let(:company) { create(:company, plan_tier: "free") }
  let(:user) { create(:user, current_workspace_id: company.id) }
  let(:project) { create(:project, billable: true, client: create(:client, company:)) }
  let(:cli_token) { CliSession.issue_for(user:, company:).last }
  let(:audit_count) { ->(entry) { Audited::Audit.where(auditable_type: "TimesheetEntry", auditable_id: entry.id).count } }

  before do
    create(:employment, company:, user:)
    user.add_role :employee, company
    create(:project_member, project:, user:)
  end

  def cli_replay_update_params(note)
    { timesheet_entry: { project_id: project.id, duration_minutes: 45, work_date: Date.current.iso8601, note:,
                         bill_status: "unbilled" } }
  end

  it "replays a committed CLI update retried with the same key after its project was archived" do
    entry = create(:timesheet_entry, user:, project:, work_date: Date.current, duration: 30)
    headers = cli_auth_headers(cli_token).merge("Idempotency-Key" => "cli-update-archived-project")

    send_request :patch, api_v1_cli_timesheet_entry_path(entry), params: cli_replay_update_params("CLI edit"), headers: headers
    expect(response).to have_http_status(:ok)
    first_answer = json_response.deep_dup
    entry_after_first = entry.reload.attributes
    audits_after_first = audit_count.call(entry)

    project.discard

    send_request :patch, api_v1_cli_timesheet_entry_path(entry), params: cli_replay_update_params("CLI edit"), headers: headers

    expect(response).to have_http_status(:ok)
    expect(json_response).to eq(first_answer)
    expect(entry.reload.attributes).to eq(entry_after_first)
    expect(audit_count.call(entry)).to eq(audits_after_first)
  end

  it "refuses a CLI update that reuses a committed update's key with a different body and writes nothing" do
    entry = create(:timesheet_entry, user:, project:, work_date: Date.current, duration: 30)
    headers = cli_auth_headers(cli_token).merge("Idempotency-Key" => "cli-update-reused-key")

    send_request :patch, api_v1_cli_timesheet_entry_path(entry), params: cli_replay_update_params("First"), headers: headers
    expect(response).to have_http_status(:ok)
    audits_after_first = audit_count.call(entry)

    send_request :patch, api_v1_cli_timesheet_entry_path(entry), params: cli_replay_update_params("Second"), headers: headers

    expect(response).to have_http_status(:unprocessable_content)
    expect(json_response["reason"]).to eq("idempotency_key_reused")
    expect(entry.reload.note).to eq("First")
    expect(audit_count.call(entry)).to eq(audits_after_first)
  end

  it "replays a committed CLI delete retried with the same key after the edit window closed" do
    last_editable_day = company.timesheet_edit_days.days.ago.to_date
    entry = create(:timesheet_entry, user:, project:, work_date: last_editable_day)
    headers = cli_auth_headers(cli_token).merge("Idempotency-Key" => "cli-delete-past-deadline")
    # The first delete runs at midday, so just past the next midnight is always inside the 24-hour receipt.
    midday = Time.current.beginning_of_day + 12.hours

    travel_to(midday) do
      send_request :delete, api_v1_cli_timesheet_entry_path(entry), headers: headers
    end
    expect(response).to have_http_status(:ok)
    discarded_at = TimesheetEntry.find(entry.id).discarded_at
    audits_after_first = audit_count.call(entry)

    travel_to(midday.tomorrow.beginning_of_day + 1.minute) do
      send_request :delete, api_v1_cli_timesheet_entry_path(entry), headers: headers
    end

    expect(response).to have_http_status(:ok)
    expect(TimesheetEntry.find(entry.id).discarded_at).to eq(discarded_at)
    expect(audit_count.call(entry)).to eq(audits_after_first)
  end

  context "with no Idempotency-Key", type: :request do
    def held_pending_create_key_count
      ActiveRecord::Base.connection.select_value("SELECT count(*) FROM timekeeping_pending_create_keys")
    end

    def keyless_cli_create_params(note, duration_minutes: 30)
      { timesheet_entry: { project_id: project.id, duration_minutes:, work_date: Date.current.iso8601, note:,
                           bill_status: "unbilled" } }
    end

    it "stores a second entry for an identical keyless create sent after the first one succeeded" do
      2.times do
        send_request :post, api_v1_cli_timesheet_entries_path, params: keyless_cli_create_params("Twice on purpose"),
                                                               headers: cli_auth_headers(cli_token)
        expect(response).to be_successful
      end

      expect(TimesheetEntry.kept.where(user:, note: "Twice on purpose").count).to eq(2)
      expect(held_pending_create_key_count).to eq(0)
    end

    it "applies every keyless CLI update, so editing back to earlier values is not answered from a receipt" do
      entry = create(:timesheet_entry, user:, project:, work_date: Date.current, duration: 30)

      [30, 60, 30].each do |minutes|
        send_request :patch, api_v1_cli_timesheet_entry_path(entry),
                     params: keyless_cli_create_params("Edited", duration_minutes: minutes),
                     headers: cli_auth_headers(cli_token)
        expect(response).to have_http_status(:ok)
      end

      expect(entry.reload.duration).to eq(30)
    end

    # Another try under the same key may still commit, so a refusal keeps the
    # key; a refused try stores no receipt, so its re-send is evaluated again.
    it "keeps the held key of a keyless create the store refuses after the claim" do
      claims = 0
      allow(Timekeeping::PendingCreateKeys).to receive(:with_key).and_wrap_original do |original, **args, &block|
        claims += 1
        original.call(**args, &block)
      end

      send_request :post, api_v1_cli_timesheet_entries_path,
                   params: keyless_cli_create_params("Refused", duration_minutes: -5),
                   headers: cli_auth_headers(cli_token)

      expect(response.status).to be_between(400, 499)
      expect(claims).to eq(1)
      expect(held_pending_create_key_count).to eq(1)
      expect(TimesheetEntry.kept.where(user:, note: "Refused")).to be_empty
    end

    it "answers a prepared-store keyless create re-sent after its committed first try failed with the stored entry" do
      prepare_local_ownership!
      # The first try's write commits, then its answer fails with a 503 before
      # it leaves the gateway, as a timeout after the commit would.
      answer_lost = false
      allow_any_instance_of(Timekeeping::Gateway).to receive(:create).and_wrap_original do |original, **args, &block|
        original.call(**args, &block).tap do
          if !answer_lost && original.receiver.context.idempotency_key
            answer_lost = true
            raise Timekeeping::EntryApiClient::Error, "the answer was lost after the write committed"
          end
        end
      end
      params = keyless_cli_create_params("Prepared keyless resend")

      send_request :post, api_v1_cli_timesheet_entries_path, params:, headers: cli_auth_headers(cli_token)
      expect(response).to have_http_status(:service_unavailable)
      stored = Timekeeping::LocalEntry.where(note: "Prepared keyless resend").sole
      counts_after_first = timekeeping_row_counts

      send_request :post, api_v1_cli_timesheet_entries_path, params:, headers: cli_auth_headers(cli_token)

      # Without a key the re-send cannot be told from a second identical save,
      # so it is answered with the stored entry's id, not as saved.
      expect(response).to have_http_status(:conflict)
      expect(json_response).to include("reason" => "matches_earlier_save", "stored_entry_id" => stored.id)
      expect(timekeeping_row_counts).to eq(counts_after_first)
      expect(Timekeeping::LocalEntry.where(note: "Prepared keyless resend").count).to eq(1)
      expect(held_pending_create_key_count).to eq(0)
    end
  end

  context "more tests 2", type: :request do
    # "A prepared-store same-key update retry replays after its project was archived, and prepared and Timekeeping delete replays are authorized with authorize_replay (show?), each shown by a test."
    it "replays a committed prepared-store CLI update retried with the same key after its project was archived" do
      prepare_local_ownership!
      stored = Timekeeping::LocalEntry.create!(company_id: company.id, user_id: user.id, project_id: project.id,
                                               work_date: Date.current, duration: 30.0, note: "before", bill_status: "unbilled")
      headers = cli_auth_headers(cli_token).merge("Idempotency-Key" => "cli-prepared-update-archived-project")

      send_request :patch, api_v1_cli_timesheet_entry_path(stored.id), params: cli_replay_update_params("CLI prepared edit"),
                                                                       headers: headers
      expect(response).to have_http_status(:ok)
      first_answer = json_response.deep_dup
      entry_after_first = Timekeeping::LocalEntry.find(stored.id).attributes
      counts_after_first = timekeeping_row_counts

      project.discard

      send_request :patch, api_v1_cli_timesheet_entry_path(stored.id), params: cli_replay_update_params("CLI prepared edit"),
                                                                       headers: headers

      expect(response).to have_http_status(:ok)
      expect(json_response).to eq(first_answer)
      expect(Timekeeping::LocalEntry.find(stored.id).attributes).to eq(entry_after_first)
      expect(timekeeping_row_counts).to eq(counts_after_first)
    end
  end

  context "more tests 3", type: :request do
    require_relative "../../../../../support/timekeeping/fake_timekeeping"
    let(:cli_resend_base_url) { "http://timekeeping.test" }
    let(:cli_resend_fake) { TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key) }

    around do |example|
      with_timekeeping_env(Timekeeping::EntryApiClient::BASE_URL_ENV, cli_resend_base_url) do
        with_timekeeping_env(Timekeeping::UserToken::PRIVATE_KEY_ENV, timekeeping_key_pair.to_pem) { example.run }
      end
    end

    before do
      cli_resend_fake.register_company(id: company.id, edit_days: company.timesheet_edit_days)
      cli_resend_fake.register_user(id: user.id, company_id: company.id, role: "employee")
      cli_resend_fake.register_project(id: project.id, company_id: company.id)
      route_timekeeping_to_fake(cli_resend_fake, base_url: cli_resend_base_url)
      TimekeepingOwnership.current.update!(owner: "timekeeping", generation: 2, handoff_step: nil)
      cli_resend_fake.generation = 2
    end

    it "stores one Timekeeping entry when a keyless CLI create that committed but timed out is run again" do
      note = "keyless-cli-resend-#{SecureRandom.hex(4)}"
      params = { timesheet_entry: { project_id: project.id, duration_minutes: 45, work_date: Date.current.iso8601, note:,
                                    bill_status: "unbilled" } }
      lost_answers = 0
      # Timekeeping commits the create, then the monolith never reads the answer.
      stub_request(:post, ->(uri) { uri.host == "timekeeping.test" && uri.path.end_with?("/entries") })
        .to_return do |request|
          answer = cli_resend_fake.call("POST", request.uri.request_uri, headers: request.headers,
                                                                         body: JSON.parse(request.body))
          if lost_answers.zero?
            lost_answers += 1
            raise Net::ReadTimeout
          end
          { status: answer.status, body: JSON.generate(answer.body),
            headers: { "Content-Type" => "application/json" }.merge(answer.headers.to_h) }
        end

      send_request :post, api_v1_cli_timesheet_entries_path, params:, headers: cli_auth_headers(cli_token)
      expect(response.status).to be >= 500

      send_request :post, api_v1_cli_timesheet_entries_path, params:, headers: cli_auth_headers(cli_token)
      # The run again is answered with the entry already stored, not as saved.
      expect(response).to have_http_status(:conflict)
      expect(json_response["reason"]).to eq("matches_earlier_save")

      stored = Timekeeping::EntryApiClient.new(base_url: cli_resend_base_url).list_entries(
        company_id: company.id, user_id: user.id, from: Date.current - 1, to: Date.current + 1
      ).select { |entry| entry["note"] == note }
      # "a save that is re-sent after a failed answer stores ONE entry, whichever client sends it: the web form (Save clicked again), the CLI/MCP path, and an API call with no `Idempotency-Key`."
      expect(stored.size).to eq(1)
      expect(json_response["stored_entry_id"]).to eq(stored.first["id"])
    end

    # Timekeeping commits the first create sent to it, then the monolith never
    # reads that answer, so the first tool call fails after its write committed.
    def lose_first_mcp_resend_answer
      lost_answers = 0
      stub_request(:post, ->(uri) { uri.host == "timekeeping.test" && uri.path.end_with?("/entries") })
        .to_return do |request|
          answer = cli_resend_fake.call("POST", request.uri.request_uri, headers: request.headers,
                                                                         body: JSON.parse(request.body))
          if lost_answers.zero?
            lost_answers += 1
            raise Net::ReadTimeout
          end
          { status: answer.status, body: JSON.generate(answer.body),
            headers: { "Content-Type" => "application/json" }.merge(answer.headers.to_h) }
        end
    end

    def call_mcp_time_create_for_resend(note, idempotency_key: nil)
      MCP::Miru::Tools::TimeCreateTool.call(
        project_id: project.id, duration_minutes: 45, work_date: Date.current.iso8601, note:,
        idempotency_key:, server_context: { authorization: cli_token }
      )
    end

    def stored_mcp_resend_entries(note)
      Timekeeping::EntryApiClient.new(base_url: cli_resend_base_url).list_entries(
        company_id: company.id, user_id: user.id, from: Date.current - 1, to: Date.current + 1
      ).select { |entry| entry["note"] == note }
    end

    it "stores one Timekeeping entry when an MCP time_create that committed but failed is called again with the same tool key" do
      note = "mcp-keyed-resend-#{SecureRandom.hex(4)}"
      lose_first_mcp_resend_answer

      expect(call_mcp_time_create_for_resend(note, idempotency_key: "mcp-tool-key-#{note}").error?).to be(true)
      expect(call_mcp_time_create_for_resend(note, idempotency_key: "mcp-tool-key-#{note}").error?).to be(false)

      expect(stored_mcp_resend_entries(note).size).to eq(1)
    end

    it "stores one Timekeeping entry when an MCP time_create that committed but failed is called again with no tool key" do
      note = "mcp-keyless-resend-#{SecureRandom.hex(4)}"
      lose_first_mcp_resend_answer

      expect(call_mcp_time_create_for_resend(note).error?).to be(true)
      resend = JSON.parse(call_mcp_time_create_for_resend(note).content.first.fetch(:text))

      # The call again is answered with the entry already stored, not as saved.
      expect(resend["status"]).to eq(409)
      expect(resend.dig("data", "reason")).to eq("matches_earlier_save")
      expect(stored_mcp_resend_entries(note).size).to eq(1)
      expect(resend.dig("data", "stored_entry_id")).to eq(stored_mcp_resend_entries(note).first["id"])
    end
  end
end
