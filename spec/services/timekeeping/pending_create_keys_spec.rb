# frozen_string_literal: true

require "rails_helper"
require "stringio"
require "digest"

RSpec.describe Timekeeping::PendingCreateKeys do
  let(:pending_keys_failed_answer) { Class.new(StandardError) }

  # A try whose answer failed: the block raises, so the key stays for the slot.
  def pending_keys_failed_try(company_id:, slot:, now: Time.current)
    used = nil
    described_class.with_key(company_id:, slot:, now:) do |key|
      used = key
      raise pending_keys_failed_answer
    end
  rescue pending_keys_failed_answer
    used
  end

  def pending_keys_successful_try(company_id:, slot:)
    described_class.with_key(company_id:, slot:) { |key| key }
  end

  def pending_keys_held_count(slot)
    ActiveRecord::Base.connection.select_value(
      ActiveRecord::Base.sanitize_sql_array(["SELECT count(*) FROM timekeeping_pending_create_keys WHERE slot_digest = ?", slot])
    )
  end

  # The test database pool holds three connections and the example holds one,
  # so at most two tries can overlap here.
  # Runs one try per thread, each on its own connection, and keeps every try
  # running until all of them hold their key. Returns the keys in thread order.
  def pending_keys_overlapping_tries(company_id:, slot:, count:)
    all_hold_a_key = Concurrent::CountDownLatch.new(count)
    Array.new(count) do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          described_class.with_key(company_id:, slot:) do |key|
            all_hold_a_key.count_down
            raise "the tries did not overlap" unless all_hold_a_key.wait(10)

            key
          end
        end
      end
    end.map(&:value)
  end

  context "more tests 10" do
    it "claims a random key that does not reveal the slot and differs between slots" do
      company = create(:company)
      other_company = create(:company)
      slot = Digest::SHA256.hexdigest("slot-one")
      other_slot = Digest::SHA256.hexdigest("slot-two")

      key = pending_keys_failed_try(company_id: company.id, slot:)
      again = pending_keys_failed_try(company_id: company.id, slot:)
      other = pending_keys_failed_try(company_id: other_company.id, slot: other_slot)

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

      first_try = pending_keys_failed_try(company_id: company.id, slot:)
      resend = pending_keys_successful_try(company_id: company.id, slot:)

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

      first_key = pending_keys_successful_try(company_id: company.id, slot:)
      later_key = pending_keys_successful_try(company_id: company.id, slot:)

      expect(later_key).not_to eq(first_key)
      expect(pending_keys_held_count(slot)).to eq(0)
    end
  end

  context "more tests 13" do
    # A release only drops the key it names, so an answer for an older,
    # already-released key cannot drop the key a pending re-send now holds.
    it "keeps the held key when a release names a key the slot no longer holds" do
      company = create(:company)
      slot = Digest::SHA256.hexdigest("pending-create-stale-release-slot")

      old_key = pending_keys_successful_try(company_id: company.id, slot:)
      held_key = pending_keys_failed_try(company_id: company.id, slot:)

      described_class.release(slot:, key: old_key)

      expect(pending_keys_failed_try(company_id: company.id, slot:)).to eq(held_key)
    end
  end

  context "more tests 14" do
    # "a save that is re-sent after a failed answer stores ONE entry, whichever client sends it: the web form (Save clicked again), the CLI/MCP path, and an API call with no `Idempotency-Key`."
    # The issue sets no time limit on the re-send.
    it "still gives a keyless create re-sent an hour after its failed answer the same key" do
      company = create(:company)
      slot = Digest::SHA256.hexdigest("pending-create-hour-later-slot")
      started_at = Time.current

      first_try = pending_keys_failed_try(company_id: company.id, slot:, now: started_at)
      resend = pending_keys_failed_try(company_id: company.id, slot:, now: started_at + 1.hour)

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

      first_key = pending_keys_failed_try(company_id: company.id, slot: own.pending_create_slot)
      resend_key = pending_keys_failed_try(company_id: company.id, slot: own_resend.pending_create_slot)
      foreign_key = pending_keys_failed_try(company_id: other_company.id, slot: foreign.pending_create_slot)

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
      first = pending_keys_failed_try(company_id: company.id, slot:, now: started)
      resend = pending_keys_failed_try(company_id: company.id, slot:, now: started + 1.hour)

      expect(first).to be_present
      expect(resend).to eq(first)
    end
  end

  context "more tests 17" do
    it "mints a new key for an identical create after the earlier one was released by a success" do
      company = create(:company)
      slot = Digest::SHA256.hexdigest("pending-create-release")

      first = pending_keys_successful_try(company_id: company.id, slot:)
      later = pending_keys_successful_try(company_id: company.id, slot:)

      expect(later).to be_present
      expect(later).not_to eq(first)
    end
  end

  context "more tests 18" do
    it "keeps held keys random and distinct for different slots" do
      company = create(:company)
      slot_a = Digest::SHA256.hexdigest("pending-create-a")
      slot_b = Digest::SHA256.hexdigest("pending-create-b")

      key_a = pending_keys_failed_try(company_id: company.id, slot: slot_a)
      key_b = pending_keys_failed_try(company_id: company.id, slot: slot_b)

      expect(key_a).not_to eq(key_b)
      expect([key_a, key_b]).not_to include(slot_a, slot_b)
    end
  end

  context "more tests 19" do
    # "a save that is re-sent after a failed answer stores ONE entry, whichever client sends it: the web form (Save clicked again), the CLI/MCP path, and an API call with no `Idempotency-Key`."
    it "gives a keyless create re-sent after a failed answer the same key as its first try" do
      company = create(:company)
      slot = SecureRandom.hex(32)

      first_try = pending_keys_failed_try(company_id: company.id, slot:)
      resend = pending_keys_failed_try(company_id: company.id, slot:)
      resend_an_hour_later = pending_keys_failed_try(company_id: company.id, slot:, now: 1.hour.from_now)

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

      first_key = pending_keys_successful_try(company_id: company.id, slot:)
      next_key = pending_keys_successful_try(company_id: company.id, slot:)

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

      held = pending_keys_failed_try(company_id: company.id, slot:)
      described_class.release(slot:, key: "#{held}-stale")
      resend = pending_keys_failed_try(company_id: company.id, slot:)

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

      keys = pending_keys_overlapping_tries(company_id: company.id, slot:, count: 2)

      expect(keys.uniq.size).to eq(2)
    end

    # "a save that is re-sent after a failed answer stores ONE entry, whichever client sends it: the web form (Save clicked again), the CLI/MCP path, and an API call with no `Idempotency-Key`."
    # Re-sends that overlap one another all forward the failed try's key;
    # Timekeeping's per-key lock makes them wait for each other, and each
    # replays the one stored entry.
    it "gives every overlapping re-send of one failed save that save's key" do
      company = create(:company)
      slot = SecureRandom.hex(32)
      failed_try = pending_keys_failed_try(company_id: company.id, slot:)

      keys = pending_keys_overlapping_tries(company_id: company.id, slot:, count: 2)

      expect(keys).to all(eq(failed_try))
    end

    # A re-send only follows a failed answer; while the first try runs, an
    # identical create is a separate save and gets its own key.
    it "does not give the key of a try still running to another create of the slot" do
      company = create(:company)
      slot = SecureRandom.hex(32)
      running = Concurrent::CountDownLatch.new(1)
      finish = Concurrent::CountDownLatch.new(1)
      first_try = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          described_class.with_key(company_id: company.id, slot:) do |key|
            running.count_down
            finish.wait(10)
            key
          end
        end
      end
      running.wait(10)

      other = pending_keys_successful_try(company_id: company.id, slot:)
      finish.count_down

      expect(other).not_to eq(first_try.value)
    end

    # The database write that ends a try can fail after Timekeeping committed.
    # Nothing has to be written to make the key available: the try's lock ends
    # with the try, so the re-send still forwards the failed try's key.
    it "gives the re-send the key of a try whose success could not be recorded" do
      company = create(:company)
      slot = SecureRandom.hex(32)
      allow(described_class).to receive(:release).and_raise(ActiveRecord::ConnectionFailed, "the release failed")

      first_try = nil
      expect do
        described_class.with_key(company_id: company.id, slot:) { |key| first_try = key }
      end.to raise_error(ActiveRecord::ConnectionFailed)
      allow(described_class).to receive(:release).and_call_original

      expect(pending_keys_successful_try(company_id: company.id, slot:)).to eq(first_try)
      expect(pending_keys_held_count(slot)).to eq(0)
    end

    # A process that dies mid-try never unlocks its key; the lock ends with its
    # database session, and the re-send takes the key.
    it "gives the re-send the key of a try whose database session ended without unlocking it" do
      company = create(:company)
      slot = SecureRandom.hex(32)
      session = ActiveRecord::Base.connection_pool.checkout
      first_try = session.exec_query(
        ActiveRecord::Base.sanitize_sql_array(
          [described_class::INSERT_SQL, company.id, slot, SecureRandom.uuid, Time.current]
        )
      ).rows.dig(0, 0)

      expect(pending_keys_successful_try(company_id: company.id, slot:)).not_to eq(first_try)

      session.disconnect!
      ActiveRecord::Base.connection_pool.remove(session)

      expect(pending_keys_successful_try(company_id: company.id, slot:)).to eq(first_try)
    end
  end

  context "with a key whose first try has ended" do
    # Timekeeping keeps a receipt until it is removed, so no timer may replace
    # a kept key whose receipt could still answer the re-send.
    it "gives a re-send days after the failed answer the same kept key" do
      company = create(:company)
      slot = SecureRandom.hex(32)
      started = Time.zone.parse("2026-12-04 10:00:00")
      failed_try = pending_keys_failed_try(company_id: company.id, slot:, now: started)

      travel_to(started + 3.days) do
        expect(pending_keys_failed_try(company_id: company.id, slot:)).to eq(failed_try)
      end
    end

    # Requests and runners turn the query cache on; a cached take would hand
    # back an earlier answer instead of the key the slot now keeps.
    it "takes the kept key with the query cache on" do
      company = create(:company)
      slot = SecureRandom.hex(32)

      ApplicationRecord.cache do
        failed_try = pending_keys_failed_try(company_id: company.id, slot:)

        expect(pending_keys_failed_try(company_id: company.id, slot:)).to eq(failed_try)
      end
    end
  end
end
