require "rails_helper"
require "stringio"
require "digest"

RSpec.describe Timekeeping::PendingCreateKeys do
  context "more tests 10" do
  it "claims a random key that does not reveal the slot and differs between slots" do
    company = create(:company)
    other_company = create(:company)
    slot = Digest::SHA256.hexdigest("slot-one")
    other_slot = Digest::SHA256.hexdigest("slot-two")

    key = described_class.claim(company_id: company.id, slot:)
    described_class.keep_for_resend(slot:, key:)
    again = described_class.claim(company_id: company.id, slot:)
    other = described_class.claim(company_id: other_company.id, slot: other_slot)

    expect(again).to eq(key)
    expect(other).not_to eq(key)
    # A key built from the request values would be predictable and could replay another action's answer.
    expect(key).to match(/\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/)
    expect(key).not_to include(slot)
  end
  end

  context "more tests 11" do
  # "a save that is re-sent after a failed answer stores ONE entry, whichever client sends it: the web form (Save clicked again), the CLI/MCP path, and an API call with no `Idempotency-Key`."
  it "gives a re-sent keyless create the key its failed first try claimed" do
    company = create(:company)
    slot = Digest::SHA256.hexdigest("pending-create-resend-slot")

    first_try = described_class.claim(company_id: company.id, slot:)
    described_class.keep_for_resend(slot:, key: first_try)
    resend = described_class.claim(company_id: company.id, slot:)

    expect(first_try).to be_a(String)
    expect(first_try).not_to be_empty
    expect(resend).to eq(first_try)
  end
  end

  context "more tests 12" do
  # A successful answer releases the held key; reusing it would replay the
  # first entry's answer and silently drop a separate save with the same values.
  it "gives an identical create after a successful one a new key, so the later save is stored" do
    company = create(:company)
    slot = Digest::SHA256.hexdigest("pending-create-after-success-slot")

    first_key = described_class.claim(company_id: company.id, slot:)
    described_class.release(slot:, key: first_key)
    later_key = described_class.claim(company_id: company.id, slot:)

    expect(later_key).not_to eq(first_key)
  end
  end

  context "more tests 13" do
  # A release only drops the key it names, so an answer for an older,
  # already-released key cannot drop the key a pending re-send now holds.
  it "keeps the held key when a release names a key the slot no longer holds" do
    company = create(:company)
    slot = Digest::SHA256.hexdigest("pending-create-stale-release-slot")

    old_key = described_class.claim(company_id: company.id, slot:)
    described_class.release(slot:, key: old_key)
    held_key = described_class.claim(company_id: company.id, slot:)

    described_class.release(slot:, key: old_key)
    described_class.keep_for_resend(slot:, key: held_key)

    expect(described_class.claim(company_id: company.id, slot:)).to eq(held_key)
  end
  end

  context "more tests 14" do
  # "a save that is re-sent after a failed answer stores ONE entry, whichever client sends it: the web form (Save clicked again), the CLI/MCP path, and an API call with no `Idempotency-Key`."
  # The issue sets no time limit on the re-send; only the 24-hour receipt
  # retention bounds how long a held key can still be replayed.
  it "still gives a keyless create re-sent an hour after its failed answer the same key" do
    company = create(:company)
    slot = Digest::SHA256.hexdigest("pending-create-hour-later-slot")
    started_at = Time.current

    first_try = described_class.claim(company_id: company.id, slot:, now: started_at)
    described_class.keep_for_resend(slot:, key: first_try)
    resend = described_class.claim(company_id: company.id, slot:, now: started_at + 1.hour)

    expect(resend).to eq(first_try)
  end
  end

  context "more tests 15" do
  it "never hands one company's held create key to another company's identical keyless create" do
    body = { project_id: 1, timesheet_entry: { duration: 30, work_date: "2026-01-07", note: "tenant check" } }.to_json
    keyless_post = lambda do |request_id|
      ActionDispatch::TestRequest.create(
        "REQUEST_METHOD" => "POST", "PATH_INFO" => "/api/v1/cli/timesheet_entries",
        "CONTENT_TYPE" => "application/json", "CONTENT_LENGTH" => body.bytesize.to_s,
        "rack.input" => StringIO.new(body), "action_dispatch.request_id" => request_id
      )
    end
    company = create(:company)
    other_company = create(:company)
    actor = create(:user)
    own = Timekeeping::WriteContext.for_request(keyless_post.call("req-claim-1"), company:, actor:, actor_kind: "cli")
    own_resend = Timekeeping::WriteContext.for_request(keyless_post.call("req-claim-2"), company:, actor:,
                                                                                         actor_kind: "cli")
    foreign = Timekeeping::WriteContext.for_request(keyless_post.call("req-claim-3"), company: other_company, actor:,
                                                                                      actor_kind: "cli")

    first_key = described_class.claim(company_id: company.id, slot: own.pending_create_slot)
    described_class.keep_for_resend(slot: own.pending_create_slot, key: first_key)
    resend_key = described_class.claim(company_id: company.id, slot: own_resend.pending_create_slot)
    foreign_key = described_class.claim(company_id: other_company.id, slot: foreign.pending_create_slot)

    expect(first_key).to be_present
    expect(resend_key).to eq(first_key)
    expect(foreign_key).to be_present
    expect(foreign_key).not_to eq(first_key)
  end
  end

  context "more tests 16" do
  it "returns the same held key to a re-send of a failed keyless create, even an hour later" do
    company = create(:company)
    slot = Digest::SHA256.hexdigest("pending-create-resend")
    started = Time.zone.parse("2026-12-04 10:00:00")

    # "a save that is re-sent after a failed answer stores ONE entry, whichever client sends it"
    first = described_class.claim(company_id: company.id, slot:, now: started)
    described_class.keep_for_resend(slot:, key: first)
    resend = described_class.claim(company_id: company.id, slot:, now: started + 1.hour)

    expect(first).to be_present
    expect(resend).to eq(first)
  end
  end

  context "more tests 17" do
  it "mints a new key for an identical create after the earlier one was released by a success" do
    company = create(:company)
    slot = Digest::SHA256.hexdigest("pending-create-release")

    first = described_class.claim(company_id: company.id, slot:)
    described_class.release(slot:, key: first)
    later = described_class.claim(company_id: company.id, slot:)

    expect(later).to be_present
    expect(later).not_to eq(first)
  end
  end

  context "more tests 18" do
  it "keeps held keys random and distinct for different slots" do
    company = create(:company)
    slot_a = Digest::SHA256.hexdigest("pending-create-a")
    slot_b = Digest::SHA256.hexdigest("pending-create-b")

    key_a = described_class.claim(company_id: company.id, slot: slot_a)
    key_b = described_class.claim(company_id: company.id, slot: slot_b)

    expect(key_a).not_to eq(key_b)
    expect([key_a, key_b]).not_to include(slot_a, slot_b)
  end
  end

  context "more tests 19" do
  # "a save that is re-sent after a failed answer stores ONE entry, whichever client sends it: the web form (Save clicked again), the CLI/MCP path, and an API call with no `Idempotency-Key`."
  it "gives a keyless create re-sent after a failed answer the same key as its first try" do
    company = create(:company)
    slot = SecureRandom.hex(32)

    first_try = described_class.claim(company_id: company.id, slot:)
    # The first try answered 503, so its key was kept for the re-send, which must find it.
    described_class.keep_for_resend(slot:, key: first_try)
    resend = described_class.claim(company_id: company.id, slot:)
    described_class.keep_for_resend(slot:, key: resend)
    resend_an_hour_later = described_class.claim(company_id: company.id, slot:, now: 1.hour.from_now)

    expect(first_try).to be_present
    expect(resend).to eq(first_try)
    expect(resend_an_hour_later).to eq(first_try)
  end
  end

  context "more tests 20" do
  # A separate identical save after a successful one must not replay the first
  # answer, or that user's second entry is silently not stored.
  it "mints a new key for an identical create after the held key was released by a success" do
    company = create(:company)
    slot = SecureRandom.hex(32)

    first_key = described_class.claim(company_id: company.id, slot:)
    described_class.release(slot:, key: first_key)
    next_key = described_class.claim(company_id: company.id, slot:)

    expect(next_key).to be_present
    expect(next_key).not_to eq(first_key)
  end
  end

  context "more tests 21" do
  # "a save that is re-sent after a failed answer stores ONE entry, whichever client sends it: the web form (Save clicked again), the CLI/MCP path, and an API call with no `Idempotency-Key`."
  # A stale release (an older key) must not drop the key a pending re-send still needs.
  it "keeps the held key when a release names a key the slot no longer holds" do
    company = create(:company)
    slot = SecureRandom.hex(32)

    held = described_class.claim(company_id: company.id, slot:)
    described_class.release(slot:, key: "#{held}-stale")
    described_class.keep_for_resend(slot:, key: held)
    resend = described_class.claim(company_id: company.id, slot:)

    expect(resend).to eq(held)
  end
  end

  context "more tests 22", committed_data: true do
  # Identical creates sent at the same time are separate saves: neither has had
  # a failed answer, so sharing one key would answer both with one entry and
  # silently drop the other person's save.
  it "gives concurrent identical keyless creates with no failed answer between them separate keys" do
    company = create(:company)
    slot = SecureRandom.hex(32)

    keys = Array.new(4) do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          described_class.claim(company_id: company.id, slot:)
        end
      end
    end.map(&:value)

    expect(keys.uniq.size).to eq(4)
  end

  # "a save that is re-sent after a failed answer stores ONE entry, whichever client sends it: the web form (Save clicked again), the CLI/MCP path, and an API call with no `Idempotency-Key`."
  # A re-send can arrive while the failed first try is still running in
  # Timekeeping; it takes the kept key, and Timekeeping's per-key lock makes it
  # wait for that try. Tries racing for one kept key never both get it, or two
  # requests would share one receipt.
  it "gives the key a failed try kept to exactly one of several concurrent re-sends" do
    company = create(:company)
    slot = SecureRandom.hex(32)
    failed_try = described_class.claim(company_id: company.id, slot:)
    described_class.keep_for_resend(slot:, key: failed_try)

    keys = Array.new(4) do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          described_class.claim(company_id: company.id, slot:)
        end
      end
    end.map(&:value)

    expect(keys.count(failed_try)).to eq(1)
    expect(keys.uniq.size).to eq(4)
  end
  end

  context "with a key a try is still using" do
    # A re-send only follows a failed answer; while the first try runs, an
    # identical create is a separate save and gets its own key.
    it "does not give the key of a try still in flight to another create of the slot" do
      company = create(:company)
      slot = SecureRandom.hex(32)

      in_flight = described_class.claim(company_id: company.id, slot:)
      other = described_class.claim(company_id: company.id, slot:)

      expect(other).not_to eq(in_flight)
    end

    # Each failed save keeps its own key, so each of two failed saves' re-sends
    # replays its own receipt and both saves stay stored.
    it "gives each of two failed identical saves' re-sends a different kept key" do
      company = create(:company)
      slot = SecureRandom.hex(32)
      first = described_class.claim(company_id: company.id, slot:)
      second = described_class.claim(company_id: company.id, slot:)
      described_class.keep_for_resend(slot:, key: first)
      described_class.keep_for_resend(slot:, key: second)

      resends = Array.new(2) { described_class.claim(company_id: company.id, slot:) }

      expect(resends).to contain_exactly(first, second)
    end

    # Timekeeping keeps a receipt until it is removed, so no timer may replace
    # a kept key whose receipt could still answer the re-send.
    it "gives a re-send days after the failed answer the same kept key" do
      company = create(:company)
      slot = SecureRandom.hex(32)
      started = Time.zone.parse("2026-12-04 10:00:00")
      failed_try = described_class.claim(company_id: company.id, slot:, now: started)
      described_class.keep_for_resend(slot:, key: failed_try)

      travel_to(started + 3.days) do
        expect(described_class.claim(company_id: company.id, slot:)).to eq(failed_try)
      end
    end

    # Requests and runners turn the query cache on; a cached take would hand
    # back an earlier answer instead of the key the slot now keeps.
    it "takes the kept key with the query cache on" do
      company = create(:company)
      slot = SecureRandom.hex(32)

      ApplicationRecord.cache do
        in_flight = described_class.claim(company_id: company.id, slot:)
        described_class.claim(company_id: company.id, slot:)
        described_class.keep_for_resend(slot:, key: in_flight)

        expect(described_class.claim(company_id: company.id, slot:)).to eq(in_flight)
      end
    end
  end
end
