# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::WriteContext do
  let(:write_context_company) { create(:company) }
  let(:write_context_actor) { create(:user) }

  it "holds the company, actor, actor kind and request id, with no agent by default" do
    context = described_class.new(
      company: write_context_company, actor: write_context_actor, actor_kind: "user", request_id: "req-ctx-1"
    )

    expect(context.company).to eq(write_context_company)
    expect(context.actor).to eq(write_context_actor)
    expect(context.actor_kind).to eq("user")
    expect(context.request_id).to eq("req-ctx-1")
    expect(context.agent).to be_nil
  end

  it "rejects an actor kind it does not know" do
    expect do
      described_class.new(company: write_context_company, actor: write_context_actor, actor_kind: "robot", request_id: "r")
    end.to raise_error(ArgumentError, /actor_kind/)
  end

  context "more tests 2" do
    it "gives byte-identical keyless creates from another actor or another company a different pending create slot" do
      company = create(:company)
      other_company = create(:company)
      actor = create(:user)
      other_actor = create(:user)
      body = '{"project_id":1,"timesheet_entry":{"duration":60,"work_date":"2026-01-07","note":"same"}}'
      keyless_post = lambda do |request_id|
        ActionDispatch::TestRequest.create(
          "REQUEST_METHOD" => "POST", "PATH_INFO" => "/api/v1/timesheet_entry",
          "CONTENT_TYPE" => "application/json", "rack.input" => StringIO.new(body),
          "CONTENT_LENGTH" => body.bytesize.to_s, "action_dispatch.request_id" => request_id
        )
      end

      first = described_class.for_request(keyless_post.call("req-a"), company:, actor:, actor_kind: "user")
      resend = described_class.for_request(keyless_post.call("req-b"), company:, actor:, actor_kind: "user")
      other_user = described_class.for_request(keyless_post.call("req-c"), company:, actor: other_actor, actor_kind: "user")
      other_tenant = described_class.for_request(keyless_post.call("req-d"), company: other_company, actor:, actor_kind: "user")

      expect(first.idempotency_key).to be_nil
      expect(first.pending_create_slot).to be_present
      expect(resend.pending_create_slot).to eq(first.pending_create_slot)
      # Receipts are scoped by company and actor; a slot that ignored either could let one user's
      # identical save share another user's held key and replay their answer.
      expect(other_user.pending_create_slot).not_to eq(first.pending_create_slot)
      expect(other_tenant.pending_create_slot).not_to eq(first.pending_create_slot)
    end
  end

  context "more tests 3", "pending create slot" do
    def keyless_create_request(body, request_id)
      ActionDispatch::TestRequest.create(
        "REQUEST_METHOD" => "POST", "PATH_INFO" => "/api/v1/cli/timesheet_entries",
        "CONTENT_TYPE" => "application/json", "RAW_POST_DATA" => body,
        "rack.input" => StringIO.new(body), "action_dispatch.request_id" => request_id
      )
    end

    # "a save that is re-sent after a failed answer stores ONE entry, whichever client sends it: the web form (Save clicked again), the CLI/MCP path, and an API call with no `Idempotency-Key`."
    it "gives two keyless POSTs with the same body and different request ids one pending create slot" do
      company = create(:company)
      actor = create(:user)
      body = '{"timesheet_entry":{"duration_minutes":30,"note":"resend"}}'

      first_try = described_class.for_request(keyless_create_request(body, "req-slot-1"), company:, actor:, actor_kind: "cli")
      resend = described_class.for_request(keyless_create_request(body, "req-slot-2"), company:, actor:, actor_kind: "cli")
      other_body = described_class.for_request(
        keyless_create_request('{"timesheet_entry":{"duration_minutes":60,"note":"resend"}}', "req-slot-3"),
        company:, actor:, actor_kind: "cli"
      )
      other_actor = described_class.for_request(keyless_create_request(body, "req-slot-4"),
                                                company:, actor: create(:user), actor_kind: "cli")

      expect(first_try.idempotency_key).to be_nil
      expect(first_try.pending_create_slot).to be_present
      expect(resend.pending_create_slot).to eq(first_try.pending_create_slot)
      expect(other_body.pending_create_slot).not_to eq(first_try.pending_create_slot)
      expect(other_actor.pending_create_slot).not_to eq(first_try.pending_create_slot)
    end

    it "sets no pending create slot when the POST sends its own Idempotency-Key" do
      request = ActionDispatch::TestRequest.create(
        "REQUEST_METHOD" => "POST", "PATH_INFO" => "/api/v1/cli/timesheet_entries",
        "HTTP_IDEMPOTENCY_KEY" => "client-key-1", "action_dispatch.request_id" => "req-slot-5"
      )

      context = described_class.for_request(request, company: create(:company), actor: create(:user), actor_kind: "cli")

      expect(context.idempotency_key).to eq("client-key-1")
      expect(context.pending_create_slot).to be_nil
    end
  end

  context "more tests 4", "key seed" do
    # "A re-send under the same `Idempotency-Key` still replays its first answer."
    it "seeds keys from the client Idempotency-Key, or the request id when none was sent" do
      company = create(:company)
      actor = create(:user)

      keyed = described_class.new(company:, actor:, actor_kind: "user", request_id: "req-seed-1", idempotency_key: "client-seed")
      keyless = described_class.new(company:, actor:, actor_kind: "import", request_id: "req-seed-2")

      expect(keyed.key_seed).to eq("client-seed")
      expect(keyless.key_seed).to eq("req-seed-2")
    end
  end

  context "more tests 5" do
    it "gives byte-identical keyless creates from another company or another actor a different pending create slot" do
      body = { project_id: 1, timesheet_entry: { duration: 60, work_date: "2026-01-07", note: "same values" } }.to_json
      keyless_post = lambda do |request_id|
        ActionDispatch::TestRequest.create(
          "REQUEST_METHOD" => "POST", "PATH_INFO" => "/api/v1/timesheet_entry",
          "CONTENT_TYPE" => "application/json", "CONTENT_LENGTH" => body.bytesize.to_s,
          "rack.input" => StringIO.new(body), "action_dispatch.request_id" => request_id
        )
      end
      company = create(:company)
      other_company = create(:company)
      actor = create(:user)
      other_actor = create(:user)

      first = described_class.for_request(keyless_post.call("req-tenant-1"), company:, actor:, actor_kind: "user")
      resend = described_class.for_request(keyless_post.call("req-tenant-2"), company:, actor:, actor_kind: "user")
      other_tenant = described_class.for_request(keyless_post.call("req-tenant-3"), company: other_company, actor:,
                                                                                    actor_kind: "user")
      other_user = described_class.for_request(keyless_post.call("req-tenant-4"), company:, actor: other_actor,
                                                                                 actor_kind: "user")

      expect(first.idempotency_key).to be_nil
      expect(first.pending_create_slot).to be_present
      expect(resend.pending_create_slot).to eq(first.pending_create_slot)
      expect(other_tenant.pending_create_slot).not_to eq(first.pending_create_slot)
      expect(other_user.pending_create_slot).not_to eq(first.pending_create_slot)
    end
  end

  context "more tests 6", "pending create slot" do
    def keyless_create_request(body, request_id:, path: "/api/v1/timesheet_entry", method: "POST")
      ActionDispatch::TestRequest.create(
        "REQUEST_METHOD" => method, "PATH_INFO" => path, "CONTENT_TYPE" => "application/json",
        "CONTENT_LENGTH" => body.bytesize.to_s, "rack.input" => StringIO.new(body),
        "action_dispatch.request_id" => request_id
      )
    end

    it "gives two keyless re-sends of one create the same pending create slot under new request ids" do
      company = create(:company)
      actor = create(:user)
      body = { project_id: 7, timesheet_entry: { duration: 60, note: "resend-slot" } }.to_json

      # "A request id is new on every re-send."
      first = described_class.for_request(keyless_create_request(body, request_id: "req-slot-1"),
                                          company:, actor:, actor_kind: "user")
      resend = described_class.for_request(keyless_create_request(body, request_id: "req-slot-2"),
                                           company:, actor:, actor_kind: "user")

      expect(first.idempotency_key).to be_nil
      expect(first.pending_create_slot).to be_present
      expect(resend.pending_create_slot).to eq(first.pending_create_slot)
    end
  end

  context "more tests 7", "pending create slot scope" do
    def slot_request(body, request_id:, method: "POST", path: "/api/v1/cli/timesheet_entries", headers: {})
      ActionDispatch::TestRequest.create(
        {
          "REQUEST_METHOD" => method, "PATH_INFO" => path, "CONTENT_TYPE" => "application/json",
          "CONTENT_LENGTH" => body.bytesize.to_s, "rack.input" => StringIO.new(body),
          "action_dispatch.request_id" => request_id
        }.merge(headers)
      )
    end

    it "separates pending create slots by body, actor and company and sets none for keyed creates or keyless updates" do
      company = create(:company)
      other_company = create(:company)
      actor = create(:user)
      other_actor = create(:user)
      body = { project_id: 3, timesheet_entry: { duration: 30, note: "scope" } }.to_json
      changed_body = { project_id: 3, timesheet_entry: { duration: 45, note: "scope" } }.to_json

      base = described_class.for_request(slot_request(body, request_id: "s1"), company:, actor:, actor_kind: "cli")
      changed = described_class.for_request(slot_request(changed_body, request_id: "s2"), company:, actor:, actor_kind: "cli")
      other_user = described_class.for_request(slot_request(body, request_id: "s3"), company:, actor: other_actor,
                                                                                      actor_kind: "cli")
      other_tenant = described_class.for_request(slot_request(body, request_id: "s4"), company: other_company, actor:,
                                                                                        actor_kind: "cli")
      keyed = described_class.for_request(slot_request(body, request_id: "s5", headers: { "HTTP_IDEMPOTENCY_KEY" => "k-9" }),
                                          company:, actor:, actor_kind: "cli")
      update = described_class.for_request(slot_request(body, request_id: "s6", method: "PATCH",
                                                              path: "/api/v1/cli/timesheet_entries/12"),
                                           company:, actor:, actor_kind: "cli")

      expect([changed, other_user, other_tenant].map(&:pending_create_slot)).to all(be_present)
      expect([changed, other_user, other_tenant].map(&:pending_create_slot)).not_to include(base.pending_create_slot)
      expect(keyed.pending_create_slot).to be_nil
      expect(keyed.idempotency_key).to eq("k-9")
      expect(update.pending_create_slot).to be_nil
      expect(update.key_seed).to eq("s6")
    end
  end

  context "more tests 8", "key seed" do
    it "seeds from the client Idempotency-Key when sent and from the request id otherwise" do
      company = create(:company)
      actor = create(:user)

      keyed = described_class.new(company:, actor:, actor_kind: "user", request_id: "req-seed-1", idempotency_key: "client-k")
      keyless = described_class.new(company:, actor:, actor_kind: "import", request_id: "req-seed-2")

      # "A re-send under the same `Idempotency-Key` still replays its first answer."
      expect(keyed.key_seed).to eq("client-k")
      expect(keyless.key_seed).to eq("req-seed-2")
    end
  end

  context "more tests 9", "keyless writes" do
    it "gives identical keyless creates from two actors different pending slots and leaves keyless updates on the request id" do
      company = create(:company)
      first_actor = create(:user)
      second_actor = create(:user)
      body = { project_id: 1, timesheet_entry: { duration: 30, work_date: "2026-12-04", note: "same" } }.to_json
      post_request = lambda do |request_id|
        ActionDispatch::TestRequest.create(
          "REQUEST_METHOD" => "POST", "PATH_INFO" => "/api/v1/cli/timesheet_entries",
          "CONTENT_TYPE" => "application/json", "rack.input" => StringIO.new(body),
          "action_dispatch.request_id" => request_id
        )
      end

      first_try = described_class.for_request(post_request.call("req-a1"), company:, actor: first_actor, actor_kind: "cli")
      resend = described_class.for_request(post_request.call("req-a2"), company:, actor: first_actor, actor_kind: "cli")
      other_actor = described_class.for_request(post_request.call("req-b1"), company:, actor: second_actor, actor_kind: "cli")

      # "a save that is re-sent after a failed answer stores ONE entry, whichever client sends it: the web form (Save clicked again), the CLI/MCP path, and an API call with no `Idempotency-Key`."
      expect(first_try.pending_create_slot).to be_present
      expect(resend.pending_create_slot).to eq(first_try.pending_create_slot)
      # Another user's byte-identical save must never share a slot, or it could replay someone else's answer.
      expect(other_actor.pending_create_slot).not_to eq(first_try.pending_create_slot)

      # An edit back to earlier values is a new edit, not a re-send: keyless updates keep the request id.
      patch_request = ActionDispatch::TestRequest.create(
        "REQUEST_METHOD" => "PATCH", "PATH_INFO" => "/api/v1/cli/timesheet_entries/7",
        "CONTENT_TYPE" => "application/json", "rack.input" => StringIO.new(body),
        "action_dispatch.request_id" => "req-patch-1"
      )
      update = described_class.for_request(patch_request, company:, actor: first_actor, actor_kind: "cli")
      expect(update.pending_create_slot).to be_nil
      expect(update.key_seed).to eq("req-patch-1")
    end
  end
end

# Generated by Descant: acceptance tests below.

RSpec.describe Timekeeping::WriteContext do
  # "Build the `Timekeeping::WriteContext` from `data_import.company`, `data_import.user`, actor kind `import`, and a request id generated with `SecureRandom.uuid`."
  it "accepts the import actor kind for a data import's write context" do
    company = create(:company)
    actor = create(:user)
    request_id = SecureRandom.uuid

    context = described_class.new(company:, actor:, actor_kind: "import", request_id:)

    expect(context.actor_kind).to eq("import")
    expect(context.company).to eq(company)
    expect(context.actor).to eq(actor)
    expect(context.request_id).to eq(request_id)
  end
end

RSpec.describe Timekeeping::WriteContext do
  let(:cli_context_company) { create(:company) }
  let(:cli_context_actor) { create(:user) }

  it "accepts the cli actor kind for CLI and MCP writes" do
    # "Build a `Timekeeping::WriteContext` with actor kind `cli` or `agent` and `request.request_id`."
    context = described_class.new(
      company: cli_context_company, actor: cli_context_actor, actor_kind: "cli", request_id: "req-cli-1"
    )

    expect(context.actor_kind).to eq("cli")
    expect(context.agent).to be_nil
  end
end

RSpec.describe Timekeeping::WriteContext, "built for a request" do
  # "Idempotency-Key and If-Match from the request reach the local owner, so retries replay and stale versions answer version_conflict"
  it "reads Idempotency-Key, If-Match and the request id from a request, and leaves blank headers nil" do
    company = create(:company)
    actor = create(:user)
    with_headers = ActionDispatch::TestRequest.create(
      "HTTP_IDEMPOTENCY_KEY" => "k-1", "HTTP_IF_MATCH" => "4", "action_dispatch.request_id" => "req-for-request-1"
    )
    blank_headers = ActionDispatch::TestRequest.create(
      "HTTP_IDEMPOTENCY_KEY" => "", "HTTP_IF_MATCH" => "  ", "action_dispatch.request_id" => "req-for-request-2"
    )

    context = described_class.for_request(with_headers, company:, actor:, actor_kind: "user")
    blank = described_class.for_request(blank_headers, company:, actor:, actor_kind: "user")

    expect(context.idempotency_key).to eq("k-1")
    expect(context.if_match).to eq("4")
    expect(context.request_id).to eq("req-for-request-1")
    expect(context.company).to eq(company)
    expect(context.actor).to eq(actor)
    expect(context.agent).to be_nil
    expect(blank.idempotency_key).to be_nil
    expect(blank.if_match).to be_nil
  end

  it "leaves both headers nil when the request sends neither, and keeps the agent it is given" do
    agent = create(:agent)
    request = ActionDispatch::TestRequest.create("action_dispatch.request_id" => "req-for-request-3")

    context = described_class.for_request(request, company: agent.company, actor: agent.user, actor_kind: "agent", agent:)

    expect(context.idempotency_key).to be_nil
    expect(context.if_match).to be_nil
    expect(context.agent).to eq(agent)
    expect(context.request_id).to eq("req-for-request-3")
  end

  it "builds without the header keywords, as callers outside a request do" do
    context = described_class.new(company: create(:company), actor: create(:user), actor_kind: "import", request_id: "r")

    expect(context.idempotency_key).to be_nil
    expect(context.if_match).to be_nil
  end
end
