# frozen_string_literal: true

require_relative "contract_example_helpers"

# Replay-only writes (contracts/timekeeping/entry_api.yml rules.replay_only):
# a PATCH, DELETE or bulk delete carrying Idempotency-Replay: only is answered
# from the caller's own stored receipt, read before the generation check, and
# otherwise answers not_found without changing anything. Needs the timekeeping_client and
# timekeeping_arrange lets. Kept apart from the idempotency group because the
# local owner, which also runs that group, does not serve replay-only deletes.
RSpec.shared_examples "timekeeping entry replay contract" do
  include TimekeepingContractExampleHelpers

  let(:replay_company) { timekeeping_arrange.company }
  let(:replay_project) { timekeeping_arrange.project(company: replay_company) }
  let(:replay_owner) { timekeeping_arrange.user(company: replay_company, role: "owner") }
  let(:replay_owner_token) { timekeeping_arrange.token_for(replay_owner) }
  let(:replay_not_found) { timekeeping_contract_error(:entry_api, "not_found") }

  def replay_entry_path(entry_id)
    timekeeping_path(:entry_api, :destroy, company_id: replay_company, entry_id:)
  end

  def replay_delete(entry_id, token, key:, generation: timekeeping_arrange.current_generation)
    timekeeping_request("DELETE", replay_entry_path(entry_id), headers: user_headers(token, generation:, key:))
  end

  def replay_only_delete(entry_id, token, key:, generation: timekeeping_arrange.current_generation)
    headers = user_headers(token, generation:, key:).merge("Idempotency-Replay" => "only", "If-Match" => "replay-only")
    timekeeping_request("DELETE", replay_entry_path(entry_id), headers:)
  end

  def replay_listed_ids
    list_entries(replay_company, replay_owner_token).body.fetch("entries").map { |entry| entry.fetch("id") }
  end

  # The stored entry and the outbox size, read through the arrange object so a
  # replay can be shown to have written nothing on either provider.
  def replay_stored_state(entry_id)
    { entry: timekeeping_arrange.stored_entry(entry_id), outbox_size: timekeeping_arrange.outbox_size }
  end

  def replay_bulk_delete_path
    timekeeping_path(:entry_api, :bulk_delete, company_id: replay_company)
  end

  def replay_bulk_delete(entry_ids, token, key:, generation: timekeeping_arrange.current_generation)
    timekeeping_request("POST", replay_bulk_delete_path, headers: user_headers(token, generation:, key:),
                                                         body: { "entry_ids" => entry_ids })
  end

  # The replay sends a generation that is never an integer, so a provider
  # that does not read Idempotency-Replay refuses it as stale_generation
  # instead of deleting (entry_api.yml rules.replay_only).
  def replay_only_bulk_delete(entry_ids, token, key:)
    headers = user_headers(token, generation: "replay-only", key:).merge("Idempotency-Replay" => "only")
    timekeeping_request("POST", replay_bulk_delete_path, headers:, body: { "entry_ids" => entry_ids })
  end

  def replay_bulk_stored_state(entry_ids)
    { entries: entry_ids.map { |entry_id| timekeeping_arrange.stored_entry(entry_id) },
      outbox_size: timekeeping_arrange.outbox_size }
  end

  def replay_bulk_entries
    Array.new(2) { timekeeping_arrange.entry(company: replay_company, user: replay_owner, project: replay_project) }
  end

  def replay_update_path(entry_id)
    timekeeping_path(:entry_api, :update, company_id: replay_company, entry_id:)
  end

  def replay_update(entry_id, token, key:, body:, extra_headers: {})
    timekeeping_request("PATCH", replay_update_path(entry_id), headers: user_headers(token, key:).merge(extra_headers),
                                                               body:)
  end

  # If-Match: replay-only is never a version, so a provider that does not read
  # Idempotency-Replay on PATCH refuses the call instead of updating
  # (entry_api.yml rules.replay_only).
  def replay_only_update(entry_id, token, key:, body:, extra_headers: {})
    replay_update(entry_id, token, key:, body:,
                                   extra_headers: extra_headers.merge("Idempotency-Replay" => "only",
                                                                      "If-Match" => "replay-only"))
  end

  def replay_update_stored_state(entry_id)
    replay_stored_state(entry_id).merge(receipts: timekeeping_arrange.stored_receipts(company: replay_company))
  end

  it "returns the first update's answer for a replay-only PATCH with the same key and body, writing nothing" do
    entry_id = timekeeping_arrange.entry(company: replay_company, user: replay_owner, project: replay_project)
    key = new_key
    body = { "note" => "Billed on first attempt", "bill_status" => "billed" }
    first = replay_update(entry_id, replay_owner_token, key:, body:)
    after_first = replay_update_stored_state(entry_id)

    replay = replay_only_update(entry_id, replay_owner_token, key:, body:)

    expect(first.status).to eq(200)
    expect([replay.status, replay.body]).to eq([first.status, first.body])
    expect(replay_update_stored_state(entry_id)).to eq(after_first)
  end

  it "answers a replay-only PATCH with no stored answer as not_found and keeps the entry as it was" do
    entry_id = timekeeping_arrange.entry(company: replay_company, user: replay_owner, project: replay_project)
    seeded = replay_update_stored_state(entry_id)

    response = replay_only_update(entry_id, replay_owner_token, key: new_key, body: { "note" => "Never written" })

    expect([response.status, response.body]).to eq([replay_not_found.fetch("status"), replay_not_found.fetch("body")])
    expect(replay_update_stored_state(entry_id)).to eq(seeded)
  end

  it "replays a stored update answer for a replay-only PATCH naming the same fingerprint over another body" do
    entry_id = timekeeping_arrange.entry(company: replay_company, user: replay_owner, project: replay_project)
    key = new_key
    named = { TimekeepingRules::RequestFingerprint::HEADER => TimekeepingRules::RequestFingerprint.digest("first") }
    first = replay_update(entry_id, replay_owner_token, key:, extra_headers: named,
                                                          body: { "note" => "First", "source" => "manual",
                                                                  "source_metadata" => {} })
    after_first = replay_update_stored_state(entry_id)

    replay = replay_only_update(entry_id, replay_owner_token, key:, extra_headers: named, body: { "note" => "First" })

    expect(first.status).to eq(200)
    expect([replay.status, replay.body]).to eq([first.status, first.body])
    expect(replay_update_stored_state(entry_id)).to eq(after_first)
  end

  it "refuses a replay-only PATCH with another fingerprint and body under a committed key as key reused" do
    entry_id = timekeeping_arrange.entry(company: replay_company, user: replay_owner, project: replay_project)
    key = new_key
    replay_update(entry_id, replay_owner_token, key:, body: { "note" => "First" })
    after_first = replay_update_stored_state(entry_id)

    response = replay_only_update(entry_id, replay_owner_token, key:, body: { "note" => "Other" })

    key_reused = timekeeping_contract_error(:idempotency, "key_reused")
    expect([response.status, response.body]).to eq([key_reused.fetch("status"), key_reused.fetch("body")])
    expect(replay_update_stored_state(entry_id)).to eq(after_first)
  end

  # A first update fingerprinted by its body alone, as every receipt stored
  # before Idempotency-Fingerprint is. The metadata holds every source key in
  # the order the monolith gateway sends them, so a provider that stores the
  # metadata with another key order fails the rebuilt match below.
  def replay_answer_fields_first_body
    { "note" => "Edited from CLI", "source" => "cli",
      "source_metadata" => { "tool" => "cli-tool", "skill" => "miru-cli", "mcp_server" => "miru" } }
  end

  # The first body as a retry rebuilds it after the entry's source fields
  # changed: the gateway reads them from the entry as it is now.
  def replay_answer_fields_retry_body(note: "Edited from CLI")
    { "note" => note, "source" => "automation", "source_metadata" => { "tool" => "runner" } }
  end

  def replay_answer_fields_header
    { TimekeepingRules::AnswerFields::HEADER => "source,source_metadata" }
  end

  it "replays a stored update answer for a replay-only PATCH whose named answer fields come from that answer" do
    entry_id = timekeeping_arrange.entry(company: replay_company, user: replay_owner, project: replay_project)
    key = new_key
    first = replay_update(entry_id, replay_owner_token, key:, body: replay_answer_fields_first_body)
    after_first = replay_update_stored_state(entry_id)

    replay = replay_only_update(entry_id, replay_owner_token, key:, body: replay_answer_fields_retry_body,
                                                                extra_headers: replay_answer_fields_header)

    expect(first.status).to eq(200)
    expect([replay.status, replay.body]).to eq([first.status, first.body])
    expect(replay_update_stored_state(entry_id)).to eq(after_first)
  end

  it "refuses a replay-only PATCH with changed source fields and no answer fields header as key reused" do
    entry_id = timekeeping_arrange.entry(company: replay_company, user: replay_owner, project: replay_project)
    key = new_key
    replay_update(entry_id, replay_owner_token, key:, body: replay_answer_fields_first_body)
    after_first = replay_update_stored_state(entry_id)

    response = replay_only_update(entry_id, replay_owner_token, key:, body: replay_answer_fields_retry_body)

    key_reused = timekeeping_contract_error(:idempotency, "key_reused")
    expect([response.status, response.body]).to eq([key_reused.fetch("status"), key_reused.fetch("body")])
    expect(replay_update_stored_state(entry_id)).to eq(after_first)
  end

  it "refuses a replay-only PATCH naming answer fields whose supplied note differs as key reused" do
    entry_id = timekeeping_arrange.entry(company: replay_company, user: replay_owner, project: replay_project)
    key = new_key
    replay_update(entry_id, replay_owner_token, key:, body: replay_answer_fields_first_body)
    after_first = replay_update_stored_state(entry_id)

    response = replay_only_update(entry_id, replay_owner_token, key:,
                                                                body: replay_answer_fields_retry_body(note: "Another edit"),
                                                                extra_headers: replay_answer_fields_header)

    key_reused = timekeeping_contract_error(:idempotency, "key_reused")
    expect([response.status, response.body]).to eq([key_reused.fetch("status"), key_reused.fetch("body")])
    expect(replay_update_stored_state(entry_id)).to eq(after_first)
  end

  it "refuses a PATCH whose If-Match is replay-only, without the replay header, as version_conflict" do
    entry_id = timekeeping_arrange.entry(company: replay_company, user: replay_owner, project: replay_project)
    seeded = replay_update_stored_state(entry_id)

    response = replay_update(entry_id, replay_owner_token, key: new_key, body: { "note" => "Never written" },
                                                           extra_headers: { "If-Match" => "replay-only" })

    conflict = timekeeping_contract_error(:entry_api, "version_conflict")
    expect([response.status, response.body]).to eq([conflict.fetch("status"), conflict.fetch("body")])
    expect(replay_update_stored_state(entry_id)).to eq(seeded)
  end

  it "returns the first bulk delete's answer for a replay-only bulk delete with the same key and ids, writing nothing" do
    entry_ids = replay_bulk_entries.sort
    key = new_key
    first = replay_bulk_delete(entry_ids, replay_owner_token, key:)
    after_first = replay_bulk_stored_state(entry_ids)

    replay = replay_only_bulk_delete(entry_ids, replay_owner_token, key:)

    expect(first.status).to eq(200)
    expect(first.body.fetch("results").pluck("result")).to eq(%w[deleted deleted])
    expect([replay.status, replay.body]).to eq([first.status, first.body])
    expect(replay_bulk_stored_state(entry_ids)).to eq(after_first)
  end

  it "answers a replay-only bulk delete with no stored answer as not_found and keeps every entry" do
    entry_ids = replay_bulk_entries.sort
    seeded = replay_bulk_stored_state(entry_ids)

    response = replay_only_bulk_delete(entry_ids, replay_owner_token, key: new_key)

    expect([response.status, response.body]).to eq([replay_not_found.fetch("status"), replay_not_found.fetch("body")])
    expect(replay_bulk_stored_state(entry_ids)).to eq(seeded)
    expect(replay_listed_ids).to match_array(entry_ids)
  end

  it "replays a stored bulk delete answer after the generation has advanced" do
    entry_ids = replay_bulk_entries.sort
    key = new_key
    first_generation = timekeeping_arrange.current_generation
    first = replay_bulk_delete(entry_ids, replay_owner_token, key:, generation: first_generation)
    after_first = replay_bulk_stored_state(entry_ids)
    timekeeping_arrange.set_generation(first_generation + 1)

    replay = replay_only_bulk_delete(entry_ids, replay_owner_token, key:)

    expect(first.status).to eq(200)
    expect([replay.status, replay.body]).to eq([first.status, first.body])
    expect(replay_bulk_stored_state(entry_ids)).to eq(after_first)
  end

  it "does not replay another actor's stored bulk delete under the same key" do
    entry_ids = replay_bulk_entries.sort
    key = new_key
    replay_bulk_delete(entry_ids, replay_owner_token, key:)
    other_owner = timekeeping_arrange.user(company: replay_company, role: "owner")
    after_first = replay_bulk_stored_state(entry_ids)

    response = replay_only_bulk_delete(entry_ids, timekeeping_arrange.token_for(other_owner), key:)

    expect([response.status, response.body]).to eq([replay_not_found.fetch("status"), replay_not_found.fetch("body")])
    expect(replay_bulk_stored_state(entry_ids)).to eq(after_first)
  end

  it "refuses a bulk delete whose generation is replay-only, without the replay header, as stale_generation" do
    entry_ids = replay_bulk_entries.sort
    seeded = replay_bulk_stored_state(entry_ids)
    headers = user_headers(replay_owner_token, generation: "replay-only", key: new_key)

    response = timekeeping_request("POST", replay_bulk_delete_path, headers:, body: { "entry_ids" => entry_ids })

    stale = timekeeping_contract_error(:entry_api, "stale_generation")
    expect([response.status, response.body]).to eq([stale.fetch("status"), stale.fetch("body")])
    expect(replay_bulk_stored_state(entry_ids)).to eq(seeded)
    expect(replay_listed_ids).to match_array(entry_ids)
  end

  it "returns the first delete's answer for a replay-only DELETE with the same key, and GET still answers not_found" do
    entry_id = timekeeping_arrange.entry(company: replay_company, user: replay_owner, project: replay_project)
    key = new_key
    first = replay_delete(entry_id, replay_owner_token, key:)
    after_first = replay_stored_state(entry_id)

    replay = replay_only_delete(entry_id, replay_owner_token, key:)

    expect(first.status).to eq(200)
    expect([replay.status, replay.body]).to eq([first.status, first.body])
    expect(replay_stored_state(entry_id)).to eq(after_first)
    expect(show_entry(replay_company, replay_owner_token, entry_id).status).to eq(replay_not_found.fetch("status"))
  end

  it "answers a replay-only DELETE with no stored answer as not_found and keeps the entry" do
    entry_id = timekeeping_arrange.entry(company: replay_company, user: replay_owner, project: replay_project)
    seeded = replay_stored_state(entry_id)
    expect(seeded[:entry].fetch("id")).to eq(entry_id)

    response = replay_only_delete(entry_id, replay_owner_token, key: new_key)

    expect([response.status, response.body]).to eq([replay_not_found.fetch("status"), replay_not_found.fetch("body")])
    expect(replay_stored_state(entry_id)).to eq(seeded)
    expect(replay_listed_ids).to eq([entry_id])
  end

  it "replays the stored answer after the generation has advanced" do
    entry_id = timekeeping_arrange.entry(company: replay_company, user: replay_owner, project: replay_project)
    key = new_key
    first_generation = timekeeping_arrange.current_generation
    first = replay_delete(entry_id, replay_owner_token, key:, generation: first_generation)
    after_first = replay_stored_state(entry_id)
    timekeeping_arrange.set_generation(first_generation + 1)

    replay = replay_only_delete(entry_id, replay_owner_token, key:, generation: first_generation)

    expect(first.status).to eq(200)
    expect([replay.status, replay.body]).to eq([first.status, first.body])
    expect(replay_stored_state(entry_id)).to eq(after_first)
  end

  it "does not replay another actor's stored delete under the same key" do
    entry_id = timekeeping_arrange.entry(company: replay_company, user: replay_owner, project: replay_project)
    key = new_key
    replay_delete(entry_id, replay_owner_token, key:)
    other_owner = timekeeping_arrange.user(company: replay_company, role: "owner")
    after_first = replay_stored_state(entry_id)

    response = replay_only_delete(entry_id, timekeeping_arrange.token_for(other_owner), key:)

    expect([response.status, response.body]).to eq([replay_not_found.fetch("status"), replay_not_found.fetch("body")])
    expect(replay_stored_state(entry_id)).to eq(after_first)
  end
end
