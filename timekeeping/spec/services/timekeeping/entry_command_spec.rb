# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::EntryCommand do
  let(:facts) do
    Timekeeping::ReferenceClient::Facts.new(
      company_id: 3, edit_days: 30, users: [Timekeeping::ReferenceClient::User.new(id: 7, role: "owner")],
      projects: [Timekeeping::ReferenceClient::Project.new(id: 11, company_id: 3, billable: true, member_user_ids: [])],
      missing_project_ids: [], agents: []
    )
  end
  let(:reference_client) { instance_double(Timekeeping::ReferenceClient, fetch: facts) }
  let(:identity) { Timekeeping::Identity.new(kind: :user, status: :verified, user_id: 7, company_id: 3, role: "owner") }

  def build(route, body: {}, entry_id: nil, headers: { "Idempotency-Key" => "key-1", "Ownership-Generation" => "1" },
            raw_body: JSON.generate(body))
    described_class.build(route:, identity:, bearer: "caller-token", company_id: 3, entry_id:, headers:, raw_body:,
                          reference_client:, today: Date.new(2026, 3, 3))
  end

  def create_body(**fields)
    { "project_id" => 11, "work_date" => "2026-03-02", "duration" => 30.0 }.merge(fields.transform_keys(&:to_s))
  end

  it "builds a create with the receipt operation, the body fingerprint and the facts" do
    command = build(:create, body: create_body)

    expect(command).to have_attributes(operation: "create ", key: "key-1", actor_id: 7, role: "owner", project_id: 11,
                                       fingerprint: Digest::SHA256.hexdigest(JSON.generate(create_body)), facts:)
    expect(reference_client).to have_received(:fetch).with(company_id: 3, project_ids: [11])
  end

  it "names the path entry id in an update's operation and fetches no project it does not name" do
    command = build(:update, entry_id: "42", body: { "note" => "x" })

    expect([command.operation, command.entry_id]).to eq(["update 42", 42])
    expect(reference_client).to have_received(:fetch).with(company_id: 3, project_ids: [])
  end

  it "counts the same fields in another key order as another body" do
    first = build(:create, body: create_body)
    reordered = build(:create, raw_body: JSON.generate(create_body.to_a.reverse.to_h))

    expect(reordered.fingerprint).not_to eq(first.fingerprint)
  end

  it "refuses a missing or blank Idempotency-Key before reading the facts" do
    [{}, { "Idempotency-Key" => " " }].each do |headers|
      expect(build(:create, body: create_body, headers:)).to eq(Timekeeping::WriteOutcome.refusal(:idempotency_key_required))
    end
    expect(reference_client).not_to have_received(:fetch)
  end

  it "refuses the caller's bearer token in the body before reading the facts" do
    outcome = build(:create, body: create_body(source_metadata: { "token" => "caller-token" }))

    expect(outcome).to eq(Timekeeping::WriteOutcome.refusal(:credential_in_body))
    expect(reference_client).not_to have_received(:fetch)
  end

  it "answers a project id that is not an id as not_found before reading the facts" do
    expect(build(:create, body: create_body(project_id: "11; DROP"))).to eq(Timekeeping::WriteOutcome.refusal(:not_found))
    expect(reference_client).not_to have_received(:fetch)
  end

  # The writer refuses a project the facts do not hold, after the receipt, so
  # a retry of a committed write still replays.
  it "leaves a project the facts do not hold for the writer to refuse" do
    allow(reference_client).to receive(:fetch).and_return(facts.with(projects: [], missing_project_ids: [11]))

    expect(build(:create, body: create_body)).to be_a(described_class)
  end

  it "answers an entry id that is not an id as not_found" do
    expect(build(:destroy, entry_id: "12abc")).to eq(Timekeeping::WriteOutcome.refusal(:not_found))
  end

  it "answers unreadable facts as reference_unavailable" do
    allow(reference_client).to receive(:fetch).and_raise(Timekeeping::ReferenceClient::Unavailable)

    expect(build(:create, body: create_body)).to eq(Timekeeping::WriteOutcome.refusal(:reference_unavailable))
  end

  it "refuses a body that is not a JSON object, or a field of the wrong shape, as a bad request" do
    ["[1]", "{not json"].each do |raw_body|
      expect { build(:create, raw_body:) }.to raise_error(ActionController::BadRequest)
    end
    expect { build(:create, body: create_body(work_date: "2026-02-30")) }.to raise_error(ActionController::BadRequest)
    expect { build(:create, body: create_body.except("duration")) }.to raise_error(ActionController::BadRequest)
    expect { build(:bulk_delete, body: { "entry_ids" => 5 }) }.to raise_error(ActionController::BadRequest)
  end

  it "refuses a source or bill_status the monolith's projection cannot store, and accepts every one it can" do
    expect { build(:create, body: create_body(source: "fax")) }.to raise_error(ActionController::BadRequest)
    expect { build(:create, body: create_body(bill_status: "paid")) }.to raise_error(ActionController::BadRequest)

    %w[manual cli mcp automation import].each do |source|
      expect(build(:create, body: create_body(source:))).to be_a(described_class)
    end
    %w[non_billable unbilled billed].each do |bill_status|
      expect(build(:create, body: create_body(bill_status:))).to be_a(described_class)
    end
  end

  it "checks the body against the shared snapshot rules for the same eleven fields, leaving project_id out" do
    expect(described_class::FIELD_SHAPES.keys).to eq(
      %w[work_date duration note source source_metadata bill_status agent_id proof_url proof_metadata external_run_id
         external_session_id]
    )
    expect(described_class::FIELD_SHAPES).to all(satisfy { |field, rule| rule == Timekeeping::SnapshotValues::RULES[field] })
  end

  it "still builds a bulk_move whose project_id is a decimal string" do
    command = build(:bulk_move, body: { "project_id" => "11", "entry_ids" => [42] })

    expect(command).to have_attributes(project_id: 11)
  end

  # "The base's EntryCommand enforces the allowed sources; this new producer bypasses it."
  # Sharing the snapshot rules must not narrow the requests the entry API accepts today.
  it "still accepts a decimal-string project_id on create and update while refusing source agent" do
    expect(build(:create, body: create_body(project_id: "11"))).to have_attributes(project_id: 11)
    expect(build(:update, entry_id: "42", body: { "project_id" => "11", "note" => "x" }))
      .to have_attributes(project_id: 11)

    expect { build(:create, body: create_body(source: "agent")) }
      .to raise_error(ActionController::BadRequest, /source/)
  end

  # Generated by Descant: acceptance tests below.
  # The replay-only rule (contracts/timekeeping/entry_api.yml rules.replay_only)
  # belongs to the single-entry DELETE and PATCH with Idempotency-Replay: only.
  # Every other route and header value keeps its normal write. A replay must
  # carry the first write's receipt identity: the verified actor, company,
  # operation, key and fingerprint.
  it "marks only a destroy or an update carrying Idempotency-Replay only as replay_only, with the first write's receipt identity" do
    replay_headers = { "Idempotency-Replay" => "only", "If-Match" => "replay-only" }
    rows = [
      { name: "a destroy with Idempotency-Replay only", route: :destroy, headers: replay_headers, replay_only: true },
      { name: "the same destroy when the facts hold no projects", route: :destroy, headers: replay_headers,
        facts: facts.with(projects: []), replay_only: true },
      { name: "a plain destroy", route: :destroy, headers: {}, replay_only: false },
      { name: "a destroy whose header value is yes", route: :destroy, headers: { "Idempotency-Replay" => "yes" },
        replay_only: false },
      { name: "a destroy whose header value is empty", route: :destroy, headers: { "Idempotency-Replay" => "" },
        replay_only: false },
      { name: "an update with If-Match replay-only", route: :update, headers: replay_headers, body: { "note" => "x" },
        replay_only: true },
      { name: "an update without If-Match", route: :update, headers: { "Idempotency-Replay" => "only" },
        body: { "note" => "x" }, replay_only: true },
      { name: "an update whose header value is yes", route: :update, headers: { "Idempotency-Replay" => "yes" },
        body: { "note" => "x" }, replay_only: false },
      { name: "a create", route: :create, headers: { "Idempotency-Replay" => "only" }, entry_id: nil,
        body: create_body, replay_only: false }
    ]

    rows.each do |row|
      allow(reference_client).to receive(:fetch).and_return(row.fetch(:facts, facts))
      body = row.fetch(:body, {})
      command = build(row[:route], entry_id: row.fetch(:entry_id, "42"), body:,
                                   headers: { "Idempotency-Key" => "key-1", "Ownership-Generation" => "1" }
                                     .merge(row[:headers]))

      expect(command.replay_only).to be(row[:replay_only]), "#{row[:name]}: replay_only was #{command.replay_only}"
      next unless row[:replay_only]

      plain = build(row[:route], entry_id: "42", body:)
      expect(command).to have_attributes(actor_id: 7, company_id: 3, operation: "#{row[:route]} 42", key: "key-1"),
                         "#{row[:name]}: wrong receipt identity in #{command.inspect}"
      expect(command.fingerprint).to eq(plain.fingerprint), "#{row[:name]}: fingerprint differs from a plain write"
    end
  end

  context "more tests 2" do
    # "A same-values retry of a non-legacy write whose receipt was stored by the other owner (Timekeeping::LocalOwner vs Timekeeping's EntryWriter) returns the stored answer instead of a 422 key-reused refusal, because both compute the same fingerprint."
    it "stores the named request fingerprint and does not match an unrelated value" do
      fingerprint_facts = Timekeeping::ReferenceClient::Facts.new(
        company_id: 3, edit_days: 30, users: [Timekeeping::ReferenceClient::User.new(id: 7, role: "owner")],
        projects: [Timekeeping::ReferenceClient::Project.new(id: 11, company_id: 3, billable: true, member_user_ids: [])],
        missing_project_ids: [], agents: []
      )
      fingerprint_reference = instance_double(Timekeeping::ReferenceClient, fetch: fingerprint_facts)
      fingerprint_identity = Timekeeping::Identity.new(kind: :user, status: :verified, user_id: 7, company_id: 3,
                                                       role: "owner")
      body = { "project_id" => 11, "work_date" => "2026-03-02", "duration" => 30.0, "bill_status" => "unbilled" }
      named = "a" * 64
      build_with = lambda do |extra_headers|
        described_class.build(route: :create, identity: fingerprint_identity, bearer: "caller-token", company_id: 3,
                              entry_id: nil,
                              headers: { "Idempotency-Key" => "key-1", "Ownership-Generation" => "1" }.merge(extra_headers),
                              raw_body: JSON.generate(body), reference_client: fingerprint_reference,
                              today: Date.new(2026, 3, 3))
      end

      command = build_with.call("Idempotency-Fingerprint" => named)
      plain = build_with.call({})

      expect(command.fingerprint).to eq(named)
      expect(command.matches_fingerprint?(named)).to be(true)
      expect(command.matches_fingerprint?("b" * 64)).to be(false)
      expect(command.matches_fingerprint?(nil)).to be(false)
      # With no header the receipt fingerprint stays the body hash.
      expect(plain.fingerprint).to eq(Digest::SHA256.hexdigest(JSON.generate(body)))
      expect(plain.matches_fingerprint?(named)).to be(false)
    end
  end

  context "more tests 3" do
    it "refuses a malformed Idempotency-Fingerprint header as a bad request instead of storing it" do
      # A wrong fingerprint stored as a receipt would make a later same-values retry look like a reused key,
      # so a value that is not 64 lowercase hex characters is refused before anything is read or written.
      ["ABC", "a" * 63, "A" * 64, "g" * 64].each do |malformed|
        headers = { "Idempotency-Key" => "key-1", "Ownership-Generation" => "1", "Idempotency-Fingerprint" => malformed }

        expect { build(:create, body: create_body, headers:) }
          .to raise_error(ActionController::BadRequest), "#{malformed.inspect} was accepted"
      end
      expect(reference_client).not_to have_received(:fetch)
    end
  end

  context "more tests 4" do
    it "matches a stored fingerprint only when it is the named request fingerprint or the body digest, never another request's" do
      first_request = Digest::SHA256.hexdigest(JSON.generate({ "project_id" => 11, "fields" => { "note" => "first" } }))
      other_request = Digest::SHA256.hexdigest(JSON.generate({ "project_id" => 11, "fields" => { "note" => "other" } }))
      headers = { "Idempotency-Key" => "key-1", "Ownership-Generation" => "1", "Idempotency-Fingerprint" => other_request }

      command = build(:create, body: create_body, headers:)

      expect(command.fingerprint).to eq(other_request)
      expect(command.matches_fingerprint?(other_request)).to be(true)
      # A receipt Timekeeping stored over this same body before the header existed still answers the retry.
      expect(command.matches_fingerprint?(Digest::SHA256.hexdigest(JSON.generate(create_body)))).to be(true)
      # The same key reused for other request values must stay a key-reused refusal.
      expect(command.matches_fingerprint?(first_request)).to be(false)
    end
  end

  context "with source fields taken from the stored answer" do
    let(:first_body) { { "note" => "First", "source" => "cli", "source_metadata" => {} } }
    let(:stored_answer) { JSON.generate({ "id" => 42, "note" => "First", "source" => "cli", "source_metadata" => {} }) }
    let(:first_digest) { Digest::SHA256.hexdigest(JSON.generate(first_body)) }
    let(:later_body) { first_body.merge("source" => "automation", "source_metadata" => { "tool" => "runner" }) }

    def answer_fields_headers(value, replay: true)
      headers = { "Idempotency-Key" => "key-1", "Ownership-Generation" => "1", "Idempotency-Answer-Fields" => value }
      replay ? headers.merge("Idempotency-Replay" => "only", "If-Match" => "replay-only") : headers
    end

    it "matches a replay-only update rebuilt with the named fields from the stored answer" do
      command = build(:update, entry_id: "42", body: later_body,
                               headers: answer_fields_headers("source,source_metadata"))

      expect(command.answer_fields).to eq(%w[source source_metadata])
      expect(command.matches_fingerprint?(first_digest)).to be(false)
      expect(command.matches_answer?(first_digest, stored_answer)).to be(true)
    end

    it "does not match when a field the retry supplied differs or is left unnamed" do
      changed_note = build(:update, entry_id: "42", body: later_body.merge("note" => "Other"),
                                    headers: answer_fields_headers("source,source_metadata"))
      metadata_only = build(:update, entry_id: "42", body: later_body, headers: answer_fields_headers("source_metadata"))

      expect(changed_note.matches_answer?(first_digest, stored_answer)).to be(false)
      expect(metadata_only.matches_answer?(first_digest, stored_answer)).to be(false)
    end

    it "does not match from a stored answer that is not a JSON object holding the named fields" do
      command = build(:update, entry_id: "42", body: later_body, headers: answer_fields_headers("source,source_metadata"))

      ["not json", JSON.generate(%w[not an entry]), JSON.generate({ "note" => "First" })].each do |answer|
        expect(command.matches_answer?(first_digest, answer)).to be(false), "#{answer.inspect} matched"
      end
    end

    it "ignores the header on an ordinary update and refuses a value naming another field on a replay-only one" do
      ordinary = build(:update, entry_id: "42", body: later_body,
                                headers: answer_fields_headers("source,source_metadata", replay: false))

      expect(ordinary.answer_fields).to eq([])
      expect(ordinary.matches_answer?(first_digest, stored_answer)).to be(false)
      expect { build(:update, entry_id: "42", body: later_body, headers: answer_fields_headers("source,note")) }
        .to raise_error(ActionController::BadRequest)
    end
  end
end

# Generated by Descant: acceptance tests below.
RSpec.describe Timekeeping::EntryCommand, "replay-only header" do
  let(:replay_facts) do
    Timekeeping::ReferenceClient::Facts.new(
      company_id: 3, edit_days: 30, users: [Timekeeping::ReferenceClient::User.new(id: 7, role: "owner")],
      projects: [Timekeeping::ReferenceClient::Project.new(id: 11, company_id: 3, billable: true, member_user_ids: [])],
      missing_project_ids: [], agents: []
    )
  end
  let(:replay_reference_client) { instance_double(Timekeeping::ReferenceClient, fetch: replay_facts) }
  let(:replay_identity) do
    Timekeeping::Identity.new(kind: :user, status: :verified, user_id: 7, company_id: 3, role: "owner")
  end

  def build_replay(route, headers, raw_body: "", entry_id: "42")
    described_class.build(route:, identity: replay_identity, bearer: "caller-token", company_id: 3, entry_id:,
                          headers: { "Idempotency-Key" => "key-1", "Ownership-Generation" => "1" }.merge(headers),
                          raw_body:, reference_client: replay_reference_client, today: Date.new(2026, 3, 3))
  end

  # "Address this in follow-up design work with an authenticated replay path; do not treat every missing entry as a successful delete."
  it "marks only a destroy or an update carrying Idempotency-Replay only as replay-only, scoped to the verified actor" do
    replay = build_replay(:destroy, { "Idempotency-Replay" => "only", "If-Match" => "replay-only" })
    plain = build_replay(:destroy, {})
    other_value = build_replay(:destroy, { "Idempotency-Replay" => "yes" })
    empty_value = build_replay(:destroy, { "Idempotency-Replay" => "" })
    patch = build_replay(:update, { "Idempotency-Replay" => "only" }, raw_body: JSON.generate("note" => "x"))
    plain_patch = build_replay(:update, {}, raw_body: JSON.generate("note" => "x"))
    create = build_replay(:create, { "Idempotency-Replay" => "only" }, entry_id: nil,
                                                                        raw_body: JSON.generate("project_id" => 11, "work_date" => "2026-03-02", "duration" => 30.0))

    expect(replay).to have_attributes(replay_only: true, actor_id: 7, company_id: 3, operation: "destroy 42",
                                      key: "key-1")
    expect(replay.fingerprint).to eq(plain.fingerprint)
    expect(patch).to have_attributes(replay_only: true, actor_id: 7, company_id: 3, operation: "update 42",
                                     key: "key-1", fingerprint: plain_patch.fingerprint)
    expect([plain, other_value, empty_value, plain_patch, create].map(&:replay_only))
      .to eq([false, false, false, false, false])
  end

  # A retried bulk delete whose first attempt discarded every entry can only reach that attempt's
  # stored answer through a replay-only call; bulk move keeps its entries visible and never needs one.
  it "marks a bulk delete carrying Idempotency-Replay only as replay-only, and no bulk move or other header value" do
    replay_header = { "Idempotency-Replay" => "only", "Ownership-Generation" => "replay-only" }
    bulk_body = JSON.generate("entry_ids" => [41, 42])
    replay = build_replay(:bulk_delete, replay_header, raw_body: bulk_body, entry_id: nil)
    plain = build_replay(:bulk_delete, {}, raw_body: bulk_body, entry_id: nil)
    other_value = build_replay(:bulk_delete, { "Idempotency-Replay" => "yes" }, raw_body: bulk_body, entry_id: nil)
    move = build_replay(:bulk_move, replay_header, entry_id: nil,
                                                   raw_body: JSON.generate("entry_ids" => [41, 42], "project_id" => 11))

    expect(replay).to have_attributes(replay_only: true, actor_id: 7, company_id: 3, operation: "bulk_delete ",
                                      key: "key-1", generation: "replay-only")
    expect(replay.fingerprint).to eq(plain.fingerprint)
    expect([plain, other_value, move].map(&:replay_only)).to eq([false, false, false])
  end
end

RSpec.describe Timekeeping::EntryCommand do
  let(:facts) do
    Timekeeping::ReferenceClient::Facts.new(
      company_id: 3, edit_days: 30, users: [Timekeeping::ReferenceClient::User.new(id: 7, role: "owner")],
      projects: [Timekeeping::ReferenceClient::Project.new(id: 11, company_id: 3, billable: true, member_user_ids: [])],
      missing_project_ids: [], agents: []
    )
  end
  let(:reference_client) { instance_double(Timekeeping::ReferenceClient, fetch: facts) }
  let(:identity) { Timekeeping::Identity.new(kind: :user, status: :verified, user_id: 7, company_id: 3, role: "owner") }

  def build_agent_run_create(fields)
    body = { "project_id" => 11, "work_date" => "2026-03-02", "duration" => 30.0 }.merge(fields)
    described_class.build(route: :create, identity:, bearer: "caller-token", company_id: 3, entry_id: nil,
                          headers: { "Idempotency-Key" => "key-run", "Ownership-Generation" => "1" },
                          raw_body: JSON.generate(body), reference_client:, today: Date.new(2026, 3, 3))
  end

  # "Add them to `WRITABLE_FIELDS` and `FIELD_SHAPES` (each nil or a String) in `timekeeping/app/services/timekeeping/entry_command.rb`, and to the presenter in `timekeeping/app/presenters/timekeeping/entry_presenter.rb`."
  it "accepts agent run and session ids only as nil or a String and refuses any other shape as a bad request" do
    command = build_agent_run_create("external_run_id" => "run_123", "external_session_id" => nil)
    expect(command.entry_fields).to include("external_run_id" => "run_123", "external_session_id" => nil)

    both_strings = build_agent_run_create("external_run_id" => "run_123", "external_session_id" => "session_123")
    expect(both_strings.entry_fields).to include("external_run_id" => "run_123", "external_session_id" => "session_123")

    both_nil = build_agent_run_create("external_run_id" => nil, "external_session_id" => nil)
    expect(both_nil.entry_fields).to include("external_run_id" => nil, "external_session_id" => nil)

    [1, 123, ["run_123"], { "id" => "run_123" }, true].each do |bad|
      expect { build_agent_run_create("external_run_id" => bad) }.to raise_error(ActionController::BadRequest)
      expect { build_agent_run_create("external_session_id" => bad) }.to raise_error(ActionController::BadRequest)
    end
  end
end
