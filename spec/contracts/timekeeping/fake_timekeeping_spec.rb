# frozen_string_literal: true

require "rails_helper"
require_relative "entry_api_examples"
require_relative "idempotency_examples"
require_relative "entry_replay_examples"
require_relative "reservations_examples"

# Each group runs in its own context, with nothing from the other groups, to
# show a provider can run one group before the others exist.
RSpec.describe TimekeepingContract::FakeTimekeeping do
  include_context "timekeeping contract fakes"

  describe "the entry API contract alone" do
    it_behaves_like "timekeeping entry API contract"
  end

  describe "the reservations contract alone" do
    it_behaves_like "timekeeping reservations contract"
  end

  describe "the idempotency contract for entries and reservations" do
    it_behaves_like "timekeeping idempotency contract", contracts: [:entry_api, :reservations]
  end

  describe "the replay-only delete contract" do
    it_behaves_like "timekeeping entry replay contract"
  end

  context "more tests 2" do
  include TimekeepingContractExampleHelpers

  it "answers a replay-only PATCH naming the first update's fingerprint with the first status and body and writes nothing" do
    company = timekeeping_arrange.company
    project = timekeeping_arrange.project(company:)
    owner = timekeeping_arrange.user(company:, role: "owner")
    token = timekeeping_arrange.token_for(owner)
    entry_id = timekeeping_arrange.entry(company:, user: owner, project:)
    path = timekeeping_path(:entry_api, :update, company_id: company, entry_id:)
    key = new_key
    fingerprint = Digest::SHA256.hexdigest("update #{entry_id} billed")
    first = timekeeping_request(
      "PATCH", path,
      headers: user_headers(token, key:).merge("Idempotency-Fingerprint" => fingerprint),
      body: { "bill_status" => "billed", "source" => "manual", "source_metadata" => {} }
    )
    after_first = { entry: timekeeping_arrange.stored_entry(entry_id), outbox_size: timekeeping_arrange.outbox_size,
                    receipts: timekeeping_arrange.stored_receipts(company:) }

    # The retry names the same request fingerprint; its body omits the source fields the first body read from the entry.
    replay = timekeeping_request(
      "PATCH", path,
      headers: user_headers(token, key:).merge("Idempotency-Fingerprint" => fingerprint,
                                               "Idempotency-Replay" => "only", "If-Match" => "replay-only"),
      body: { "bill_status" => "billed" }
    )

    expect(first.status).to eq(200)
    # "After cutover, an identical retry with the same `Idempotency-Key` returns the first answer (same status and body) and stores nothing new, for any update whose first attempt committed, including one that made the entry non-editable."
    expect([replay.status, replay.body]).to eq([first.status, first.body])
    expect({ entry: timekeeping_arrange.stored_entry(entry_id), outbox_size: timekeeping_arrange.outbox_size,
             receipts: timekeeping_arrange.stored_receipts(company:) }).to eq(after_first)
  end
  end

  context "more tests 3" do
  include TimekeepingContractExampleHelpers

  it "answers a replay-only PATCH with no stored receipt as not_found and stores nothing new" do
    company = timekeeping_arrange.company
    project = timekeeping_arrange.project(company:)
    owner = timekeeping_arrange.user(company:, role: "owner")
    token = timekeeping_arrange.token_for(owner)
    entry_id = timekeeping_arrange.entry(company:, user: owner, project:)
    path = timekeeping_path(:entry_api, :update, company_id: company, entry_id:)
    seeded = { entry: timekeeping_arrange.stored_entry(entry_id), outbox_size: timekeeping_arrange.outbox_size,
               receipts: timekeeping_arrange.stored_receipts(company:) }

    response = timekeeping_request(
      "PATCH", path,
      headers: user_headers(token, key: new_key).merge("Idempotency-Replay" => "only", "If-Match" => "replay-only"),
      body: { "bill_status" => "billed" }
    )

    not_found = timekeeping_contract_error(:entry_api, "not_found")
    expect([response.status, response.body]).to eq([not_found.fetch("status"), not_found.fetch("body")])
    expect({ entry: timekeeping_arrange.stored_entry(entry_id), outbox_size: timekeeping_arrange.outbox_size,
             receipts: timekeeping_arrange.stored_receipts(company:) }).to eq(seeded)
  end
  end

  context "more tests 4" do
  include TimekeepingContractExampleHelpers

  it "answers a replay-only PATCH from another actor or another company under a committed update's key as not_found and changes nothing" do
    company = timekeeping_arrange.company
    project = timekeeping_arrange.project(company:)
    owner = timekeeping_arrange.user(company:, role: "owner")
    entry_id = timekeeping_arrange.entry(company:, user: owner, project:)
    key = new_key
    body = { "note" => "Billed by the owner", "bill_status" => "billed" }
    update_path = ->(path_company) { timekeeping_path(:entry_api, :update, company_id: path_company, entry_id:) }
    replay_only = { "Idempotency-Replay" => "only", "If-Match" => "replay-only" }

    first = timekeeping_request("PATCH", update_path.call(company),
                                headers: user_headers(timekeeping_arrange.token_for(owner), key:), body:)
    expect(first.status).to eq(200)
    after_first = { entry: timekeeping_arrange.stored_entry(entry_id), outbox_size: timekeeping_arrange.outbox_size }
    not_found = timekeeping_contract_error(:entry_api, "not_found")

    # A receipt is scoped to the company, acting user, entry and key, so another user of the same
    # company who sends the same key and body gets no stored answer and no write.
    colleague = timekeeping_arrange.user(company:, role: "owner")
    colleague_replay = timekeeping_request(
      "PATCH", update_path.call(company),
      headers: user_headers(timekeeping_arrange.token_for(colleague), key:).merge(replay_only), body:
    )
    expect([colleague_replay.status, colleague_replay.body]).to eq([not_found.fetch("status"), not_found.fetch("body")])

    other_company = timekeeping_arrange.company
    outsider = timekeeping_arrange.user(company: other_company, role: "owner")
    outsider_replay = timekeeping_request(
      "PATCH", update_path.call(other_company),
      headers: user_headers(timekeeping_arrange.token_for(outsider), key:).merge(replay_only), body:
    )
    expect([outsider_replay.status, outsider_replay.body]).to eq([not_found.fetch("status"), not_found.fetch("body")])
    expect(outsider_replay.body.to_s).not_to include("Billed by the owner")

    expect({ entry: timekeeping_arrange.stored_entry(entry_id), outbox_size: timekeeping_arrange.outbox_size })
      .to eq(after_first)
  end
  end
end

RSpec.describe TimekeepingContract::FakeTimekeeping, "in token mode" do
  let(:token_mode_company) { create(:company) }
  let(:token_mode_project) { create(:project, billable: true, client: create(:client, company: token_mode_company)) }
  let(:token_mode_fake) { described_class.new(token_public_key: timekeeping_key_pair.public_key) }
  let(:token_mode_entries_path) { "/v1/companies/#{token_mode_company.id}/entries" }

  def token_mode_member(role, extra_role: nil)
    create(:user, current_workspace_id: token_mode_company.id).tap do |user|
      create(:employment, company: token_mode_company, user:)
      user.add_role role, token_mode_company
      user.add_role extra_role, token_mode_company if extra_role
      token_mode_fake.register_user(id: user.id, company_id: token_mode_company.id, role: (extra_role || role).to_s)
    end
  end

  def token_mode_token(user, private_key: timekeeping_key_pair, **options)
    Timekeeping::UserToken.mint(user:, company: token_mode_company, private_key:, **options)
  end

  def token_mode_headers(token, **extra)
    { "Authorization" => "Bearer #{token}", "Ownership-Generation" => token_mode_fake.generation.to_s,
      "Idempotency-Key" => SecureRandom.uuid }.merge(extra)
  end

  def token_mode_create_body
    { "project_id" => token_mode_project.id, "work_date" => Date.current.iso8601, "duration" => 30.0,
      "note" => "token mode", "source" => "manual", "source_metadata" => {} }
  end

  before do
    token_mode_fake.register_company(id: token_mode_company.id, edit_days: token_mode_company.timesheet_edit_days)
    token_mode_fake.register_project(id: token_mode_project.id, company_id: token_mode_company.id)
  end

  it "creates an entry for a registered monolith user signed with a real write token" do
    admin = token_mode_member(:admin)

    response = token_mode_fake.call("POST", token_mode_entries_path, headers: token_mode_headers(token_mode_token(admin)),
                                                                     body: token_mode_create_body)

    expect(response.status).to eq(201)
    expect(token_mode_fake.stored_entry(response.body.fetch("id"))["user_id"]).to eq(admin.id)
  end

  it "accepts a create naming a registered monolith agent with its run ids and refuses unregistered agents" do
    admin = token_mode_member(:admin)
    agent_id = 7001
    token_mode_fake.register_agent(id: agent_id, company_id: token_mode_company.id, user_id: admin.id)
    token_mode_fake.register_agent(id: agent_id + 1, company_id: token_mode_company.id + 1, user_id: admin.id)
    create_with = lambda do |fields|
      token_mode_fake.call("POST", token_mode_entries_path, headers: token_mode_headers(token_mode_token(admin)),
                                                            body: token_mode_create_body.merge(fields))
    end

    created = create_with.call("agent_id" => agent_id, "external_run_id" => "run_123",
                               "external_session_id" => "session_123")

    expect(created.status).to eq(201)
    expect(created.body).to include("agent_id" => agent_id, "external_run_id" => "run_123",
                                    "external_session_id" => "session_123")
    expect(token_mode_fake.outbox.last.fetch("entry"))
      .to include("agent_id" => agent_id, "external_run_id" => "run_123", "external_session_id" => "session_123")
    expect(create_with.call("agent_id" => agent_id + 1).status).to eq(404)
    expect(create_with.call("agent_id" => agent_id + 2).status).to eq(404)
  end

  it "stores an agent create as pending_review and refuses a later create naming an agent it detached" do
    admin = token_mode_member(:admin)
    agent_id = 7101
    token_mode_fake.register_agent(id: agent_id, company_id: token_mode_company.id, user_id: admin.id)
    create_with = lambda do |fields|
      token_mode_fake.call("POST", token_mode_entries_path, headers: token_mode_headers(token_mode_token(admin)),
                                                            body: token_mode_create_body.merge(fields))
    end

    agent_entry = create_with.call("agent_id" => agent_id, "review_status" => "approved")
    plain_entry = create_with.call("review_status" => "approved")

    expect([agent_entry.status, plain_entry.status]).to eq([201, 201])
    expect(agent_entry.body["review_status"]).to eq("pending_review")
    expect(plain_entry.body["review_status"]).to eq("not_required")
    expect(token_mode_fake.stored_entry(agent_entry.body.fetch("id"))["review_status"]).to eq("pending_review")

    credential = token_mode_fake.add_service(company_id: token_mode_company.id, name: "agent-boundary",
                                             operations: ["detach_entries"])
    detach = token_mode_fake.call(
      "POST", "/v1/companies/#{token_mode_company.id}/agents/#{agent_id}/detach-entries",
      headers: { "Authorization" => "Bearer #{credential}" },
      body: { "operation_id" => SecureRandom.uuid, "generation" => token_mode_fake.generation }
    )

    expect([detach.status, detach.body]).to eq([200, { "detached" => 1 }])
    expect(create_with.call("agent_id" => agent_id).status).to eq(404)
  end

  it "answers 401 for a token signed with another key, an expired token and a read token on a write" do
    admin = token_mode_member(:admin)
    tokens = [
      token_mode_token(admin, private_key: OpenSSL::PKey::RSA.generate(2048)),
      token_mode_token(admin, now: 2.minutes.ago),
      token_mode_token(admin, purpose: :read)
    ]

    tokens.each do |token|
      response = token_mode_fake.call("POST", token_mode_entries_path, headers: token_mode_headers(token),
                                                                       body: token_mode_create_body)
      expect(response.status).to eq(401)
    end
  end

  it "answers 404 when the token's company is not the path's company" do
    admin = token_mode_member(:admin)
    other_company = create(:company)

    response = token_mode_fake.call("POST", "/v1/companies/#{other_company.id}/entries",
                                    headers: token_mode_headers(token_mode_token(admin)), body: token_mode_create_body)

    expect(response.status).to eq(404)
  end

  it "refuses an employee-first admin's update of a reserved entry through the locked-entry rule with entry_locked" do
    employee_first_admin = token_mode_member(:employee, extra_role: :admin)
    entry = token_mode_fake.add_entry(company_id: token_mode_company.id, user_id: employee_first_admin.id,
                                      project_id: token_mode_project.id, work_date: Date.current.iso8601)
    token_mode_fake.add_reservation(entry_id: entry.fetch("id"), invoice_id: 1, state: "provisional", disposition: "keep")

    response = token_mode_fake.call("PATCH", "#{token_mode_entries_path}/#{entry.fetch("id")}",
                                    headers: token_mode_headers(token_mode_token(employee_first_admin)),
                                    body: { "note" => "edited while locked" })

    locked = TimekeepingContract.load(:entry_api).fetch("errors").fetch("entry_locked")
    expect([response.status, response.body]).to eq([locked.fetch("status"), locked.fetch("body")])
    expect(token_mode_fake.stored_entry(entry.fetch("id"))["note"]).not_to eq("edited while locked")
  end

  # Generated by Descant: acceptance tests.
  # Acceptance: "Policies authorize the returned record."
  # An entry that changes after the monolith authorized it must not be deleted under that stale authorization.
  it "refuses a delete whose If-Match names a version the entry has moved past and keeps the entry" do
    admin = token_mode_member(:admin)
    entry = token_mode_fake.add_entry(company_id: token_mode_company.id, user_id: admin.id,
                                      project_id: token_mode_project.id, work_date: Date.current.iso8601)

    response = token_mode_fake.call("DELETE", "#{token_mode_entries_path}/#{entry.fetch("id")}",
                                    headers: token_mode_headers(token_mode_token(admin),
                                                                "If-Match" => (entry.fetch("version") + 5).to_s))

    expect(response.status).to eq(409)
    expect(response.body["reason"]).to eq("version_conflict")
    expect(token_mode_fake.stored_entry(entry.fetch("id"))["discarded_at"]).to be_nil
  end

  it "refuses a write carrying its own signed bearer nested in source_metadata" do
    admin = token_mode_member(:admin)
    token = token_mode_token(admin)
    body = token_mode_create_body.merge("source_metadata" => { "tool" => { "auth" => token } })

    response = token_mode_fake.call("POST", token_mode_entries_path, headers: token_mode_headers(token), body:)

    expect(response.status).to eq(422)
    expect(response.body["reason"]).to eq("credential_in_body")
  end

  it "refuses a write whose duration is not a JSON number, as Timekeeping does" do
    admin = token_mode_member(:admin)

    response = token_mode_fake.call("POST", token_mode_entries_path, headers: token_mode_headers(token_mode_token(admin)),
                                                                     body: token_mode_create_body.merge("duration" => "30"))

    expect(response.status).to eq(400)
  end

  it "records each request with its method, path and headers" do
    admin = token_mode_member(:admin)
    headers = token_mode_headers(token_mode_token(admin), "X-Request-Id" => "req-token-mode")

    token_mode_fake.call("POST", token_mode_entries_path, headers:, body: token_mode_create_body)

    expect(token_mode_fake.requests.size).to eq(1)
    expect(token_mode_fake.requests.first).to include(method: "POST", path: token_mode_entries_path)
    expect(token_mode_fake.requests.first[:headers]).to include("X-Request-Id" => "req-token-mode",
                                                               "Ownership-Generation" => token_mode_fake.generation.to_s)
  end

  it "answers the real clients' HTTP requests through the bridge" do
    admin = token_mode_member(:admin)
    route_timekeeping_to_fake(token_mode_fake, base_url: "http://timekeeping.test")
    entry = token_mode_fake.add_entry(company_id: token_mode_company.id, user_id: admin.id,
                                      project_id: token_mode_project.id, work_date: Date.current.iso8601)

    entries = with_timekeeping_env(Timekeeping::UserToken::PRIVATE_KEY_ENV, timekeeping_key_pair.to_pem) do
      Timekeeping::EntryApiClient.new(base_url: "http://timekeeping.test").list_entries(
        company_id: token_mode_company.id, user_id: admin.id, from: Date.current - 1, to: Date.current + 1
      )
    end

    expect(entries.pluck("id")).to eq([entry.fetch("id")])
    expect(token_mode_fake.requests.first[:headers]["Authorization"]).to start_with("Bearer ")
  end

  # The shared replay contract runs the fake without tokens and as an owner, so
  # this example keeps replay-only deletes covered for a verified write token
  # and an admin. The receipt is read before the generation check, and a
  # replay with no receipt never runs the delete itself.
  it "replays an admin's committed delete after the generation advances and refuses a replay with no receipt" do
    admin = token_mode_member(:admin)
    token = token_mode_token(admin)
    deleted = token_mode_fake.add_entry(company_id: token_mode_company.id, user_id: admin.id,
                                        project_id: token_mode_project.id, work_date: Date.current.iso8601)
    kept = token_mode_fake.add_entry(company_id: token_mode_company.id, user_id: admin.id,
                                     project_id: token_mode_project.id, work_date: Date.current.iso8601)
    path = ->(entry) { "#{token_mode_entries_path}/#{entry.fetch("id")}" }
    replay_only = { "Idempotency-Replay" => "only", "If-Match" => "replay-only" }
    key = SecureRandom.uuid

    first = token_mode_fake.call("DELETE", path.call(deleted),
                                 headers: token_mode_headers(token, "Idempotency-Key" => key,
                                                                    "If-Match" => deleted.fetch("version").to_s))
    expect(first.status).to eq(200)
    after_first = { entry: token_mode_fake.stored_entry(deleted.fetch("id")), outbox_size: token_mode_fake.outbox.size }
    stale_generation = token_mode_fake.generation
    token_mode_fake.generation = stale_generation + 1

    replay = token_mode_fake.call("DELETE", path.call(deleted),
                                  headers: token_mode_headers(token, "Idempotency-Key" => key,
                                                                     "Ownership-Generation" => stale_generation.to_s,
                                                                     **replay_only))
    expect([replay.status, replay.body]).to eq([first.status, first.body])
    expect({ entry: token_mode_fake.stored_entry(deleted.fetch("id")), outbox_size: token_mode_fake.outbox.size })
      .to eq(after_first)

    missing = token_mode_fake.call("DELETE", path.call(kept), headers: token_mode_headers(token, **replay_only))
    expect([missing.status, missing.body]).to eq([404, { "reason" => "not_found" }])
    expect(token_mode_fake.stored_entry(kept.fetch("id"))).to include("discarded_at" => nil,
                                                                      "version" => kept.fetch("version"))
    expect(token_mode_fake.outbox.size).to eq(after_first[:outbox_size])
  end
end

RSpec.describe Timekeeping::FakeLocalOwner do
  it "records each call with its keywords and answers the outcome it was given" do
    outcome = Timekeeping::LocalOwner::Outcome.new(status: 201, body: { "id" => 7 })
    local_owner = described_class.new(outcome:)

    answer = local_owner.call(operation: :create, company_id: 1, generation: 2, actor: :an_actor, params: {})

    expect(answer).to be(outcome)
    expect(local_owner.calls).to eq([
      { method: :call, kwargs: { operation: :create, company_id: 1, generation: 2, actor: :an_actor, params: {} } }
    ])
  end
end

# Generated by Descant: acceptance tests below.
RSpec.describe TimekeepingContract::FakeTimekeeping, "in token mode with a detach service token" do
  # "Make the fake (`spec/support/timekeeping/fake_timekeeping.rb`) check a service token's operations against `BACKGROUND_OPERATIONS`."
  # "The token's operations are exactly `[\"agents.detach_entries\"]`, each one is in `BACKGROUND_OPERATIONS`, and the fake refuses a token naming `detach_entries`."
  it "refuses a service token naming bare detach_entries and one bound to another company, and changes no entry" do
    fake = described_class.new(token_public_key: timekeeping_key_pair.public_key)
    company_id = 41
    agent_id = fake.add_agent(company_id:, user_id: 7)
    entry = fake.add_entry(company_id:, user_id: 7, project_id: 1, agent_id:)
    path = "/v1/companies/#{company_id}/agents/#{agent_id}/detach-entries"
    send_detach = lambda do |token|
      fake.call("POST", path, headers: { "Authorization" => "Bearer #{token}", "X-Request-Id" => SecureRandom.uuid },
                              body: { "operation_id" => SecureRandom.uuid, "generation" => fake.generation })
    end

    bare = Timekeeping::ServiceToken.mint(company_id:, operations: ["detach_entries"], private_key: timekeeping_key_pair)
    other_company = Timekeeping::ServiceToken.mint(company_id: company_id + 1, operations: ["agents.detach_entries"],
                                                   private_key: timekeeping_key_pair)
    wrong_key = Timekeeping::ServiceToken.mint(company_id:, operations: ["agents.detach_entries"],
                                               private_key: OpenSSL::PKey::RSA.generate(2048))
    now = Time.current.to_i
    signed_claims = { typ: "timekeeping_service", sub: "forged", company_id:, operations: ["agents.detach_entries"],
                      iat: now, exp: now + 60, jti: SecureRandom.uuid }
    shared_secret = SecureRandom.hex(32)
    hmac_signed = JWT.encode(signed_claims, shared_secret, "HS256")
    # Correctly signed, but the real verifier refuses a scalar operations claim.
    scalar_operations = JWT.encode(signed_claims.merge(operations: "agents.detach_entries"), timekeeping_key_pair,
                                   "RS256")

    expect(send_detach.call(bare).status).to eq(403)
    expect(send_detach.call(other_company).status).to eq(404)
    expect(send_detach.call(wrong_key).status).to eq(401)
    expect(send_detach.call(hmac_signed).status).to eq(401)
    expect(send_detach.call(shared_secret).status).to eq(401)
    expect(send_detach.call(scalar_operations).status).to eq(401)
    expect(fake.stored_entry(entry["id"])["agent_id"]).to eq(agent_id)

    granted = Timekeeping::ServiceToken.mint(company_id:, operations: ["agents.detach_entries"],
                                             private_key: timekeeping_key_pair)
    granted_answer = send_detach.call(granted)
    expect(granted_answer.status).to eq(200)
    expect(granted_answer.body["detached"]).to eq(1)
    expect(fake.stored_entry(entry["id"])["agent_id"]).to be_nil
  end
end
