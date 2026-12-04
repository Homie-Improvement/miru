# frozen_string_literal: true

require "rails_helper"
require "webmock/rspec"

# The facts that decide a user-delegated write are the ones the monolith
# signed into its token, read while it forwarded the write; Timekeeping never
# calls the monolith back for them.
RSpec.describe "Entry write routes", "on signed write facts" do
  include_context "timekeeping entry writes"
  include_context "timekeeping entry writes without transactional fixtures"

  let(:company) { timekeeping_arrange.company }
  let(:project) { timekeeping_arrange.project(company:) }
  let(:owner) { timekeeping_arrange.user(company:, role: "owner") }
  let(:colleague) { timekeeping_arrange.user(company:, role: "employee") }
  let(:owner_agent) { timekeeping_arrange.agent(company:, user: owner) }
  let(:entries_path) { "/v1/companies/#{company}/entries" }

  def signed_write(method, path, token, body = nil)
    headers = { "Content-Type" => "application/json", "Authorization" => "Bearer #{token}",
                "Ownership-Generation" => timekeeping_arrange.current_generation.to_s,
                "Idempotency-Key" => SecureRandom.uuid }
    process(method, path, params: body && JSON.generate(body), headers:)
    response
  end

  def agent_create_body
    { "project_id" => project, "work_date" => "2026-03-02", "duration" => 30.0, "source" => "automation",
      "source_metadata" => {}, "agent_id" => owner_agent }
  end

  def store_detach_receipt(mark)
    ServiceIdempotencyReceipt.create!(
      company_id: company, actor_name: "agent-boundary",
      operation: Timekeeping::ServiceCommands.operation_name(:detach_entries, owner_agent), key: SecureRandom.uuid,
      fingerprint: "a" * 64, status: 200, body: '{"detached":0}', created_at: Time.current, monolith_fact_mark: mark
    )
  end

  it "refuses an agent create when the agent's detach mark is above the token's fact mark, or missing" do
    [41, nil].each do |mark|
      ServiceIdempotencyReceipt.delete_all
      store_detach_receipt(mark)

      signed_write(:post, entries_path, timekeeping_arrange.token_for(owner, fact_mark: 40), agent_create_body)

      expect([mark, response.status, response.parsed_body]).to eq([mark, 404, { "reason" => "not_found" }])
    end
    expect(Entry.count).to eq(0)
  end

  it "writes an agent create when the agent's detach mark is at or below the token's fact mark, or 0" do
    [40, 0].each do |mark|
      ServiceIdempotencyReceipt.delete_all
      store_detach_receipt(mark)

      signed_write(:post, entries_path, timekeeping_arrange.token_for(owner, fact_mark: 40), agent_create_body)

      expect([mark, response.status]).to eq([mark, 201])
    end
    expect(Entry.where(agent_id: owner_agent).count).to eq(2)
  end

  it "answers version_conflict for an update whose stored agent the signed facts never asked about" do
    entry_id = timekeeping_arrange.entry(company:, user: owner, project:, agent_id: owner_agent)
    uncovered = timekeeping_arrange.token_for(owner, agents: [], missing_agent_ids: [])

    signed_write(:patch, "#{entries_path}/#{entry_id}", uncovered, { "note" => "Edited" })

    expect([response.status, response.parsed_body]).to eq([409, { "reason" => "version_conflict" }])
    expect(Entry.find(entry_id).note).to eq("Design review")
  end

  it "answers not_found for an update whose stored agent the facts list as missing" do
    entry_id = timekeeping_arrange.entry(company:, user: owner, project:, agent_id: owner_agent)
    deleted_agent = timekeeping_arrange.token_for(owner, agents: [], missing_agent_ids: [owner_agent])

    signed_write(:patch, "#{entries_path}/#{entry_id}", deleted_agent, { "note" => "Edited" })

    expect([response.status, response.parsed_body]).to eq([404, { "reason" => "not_found" }])
    expect(Entry.find(entry_id).note).to eq("Design review")
  end

  # An owner edits a colleague's entry without naming its user, as a manager
  # changing only the duration does.
  it "updates a colleague's entry for an owner who sends no user_id" do
    entry_id = timekeeping_arrange.entry(company:, user: colleague, project:)

    signed_write(:patch, "#{entries_path}/#{entry_id}", timekeeping_arrange.token_for(owner), { "duration" => 15.0 })

    expect(response.status).to eq(200)
    expect(Entry.find(entry_id).attributes).to include("duration" => 15.0, "user_id" => colleague)
  end

  it "refuses a create naming a user the signed facts do not list as employed, and writes nothing" do
    colleague
    not_listed = timekeeping_arrange.token_for(owner, users: [{ id: owner, role: "owner" }])

    signed_write(:post, entries_path, not_listed,
                 { "project_id" => project, "work_date" => "2026-03-02", "duration" => 30.0, "user_id" => colleague,
                   "source" => "manual", "source_metadata" => {} })

    expect(response.status).not_to eq(201)
    expect(Entry.count).to eq(0)
  end
end
