# frozen_string_literal: true

require_relative "../spec_helper"
require "json"

# "Follow-up work should rebuild omitted source values from the receipt's stored answer while still checking every value the retry supplies."
RSpec.describe TimekeepingRules::AnswerFields do
  describe ".parse" do
    it "accepts only source field names in the answer-fields header value" do
      expect(described_class.parse("source_metadata")).to eq(["source_metadata"])
      expect(described_class.parse("source,source_metadata")).to contain_exactly("source", "source_metadata")

      # A name outside the two source fields would let a retry skip the check on a value it supplied.
      ["note", "bill_status", "source,note", "project_id", "", nil].each do |value|
        expect(described_class.parse(value)).to be_nil
      end
    end
  end

  describe ".rebuilt_body" do
    let(:first_body) do
      { "project_id" => 11, "duration" => 45.0, "note" => "First", "source" => "cli", "source_metadata" => {} }
    end
    let(:answer) { first_body.merge("id" => 5, "bill_status" => "billed") }
    let(:retry_body) { first_body.merge("source" => "automation", "source_metadata" => { "tool" => "runner" }) }

    it "takes only the named fields from the stored answer, keeps the first body's key order and leaves the retry body unchanged" do
      rebuilt = described_class.rebuilt_body(retry_body, answer:, fields: %w[source source_metadata])

      expect(JSON.generate(rebuilt)).to eq(JSON.generate(first_body))
      expect(retry_body).to include("source" => "automation", "source_metadata" => { "tool" => "runner" })
    end

    it "keeps every value the retry supplies outside the named fields" do
      manual_retry = retry_body.merge("source" => "manual")
      only_metadata = described_class.rebuilt_body(manual_retry, answer:, fields: %w[source_metadata])
      expect(only_metadata).to eq(first_body.merge("source" => "manual"))

      changed_note = retry_body.merge("note" => "Other")
      rebuilt = described_class.rebuilt_body(changed_note, answer:, fields: %w[source source_metadata])
      expect(rebuilt.fetch("note")).to eq("Other")
      # A retry that changed a supplied value never digests to the first body.
      expect(TimekeepingRules::RequestFingerprint.digest(rebuilt))
        .not_to eq(TimekeepingRules::RequestFingerprint.digest(first_body))
    end

    # An answer that cannot supply a value gives a miss, never a guessed match.
    {
      "no field is named" => [:retry_body, :answer, []],
      "the answer is not a Hash" => [:retry_body, "not a hash", %w[source_metadata]],
      "the answer lacks a named field" => [:retry_body, { "id" => 5, "source" => "cli" }, %w[source_metadata]],
      "the body lacks a named field" => [{ "note" => "First" }, :answer, %w[source_metadata]]
    }.each do |situation, (body, stored_answer, fields)|
      it "returns nil when #{situation}" do
        body = send(body) if body.is_a?(Symbol)
        stored_answer = send(stored_answer) if stored_answer.is_a?(Symbol)

        expect(described_class.rebuilt_body(body, answer: stored_answer, fields:)).to be_nil
      end
    end
  end
end
