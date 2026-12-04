# frozen_string_literal: true

require_relative "../spec_helper"
require "json"

RSpec.describe TimekeepingRules::AnswerFields do
  context "more tests 2" do
    # "Follow-up work should rebuild omitted source values from the receipt's stored answer while still checking every value the retry supplies."
    it "accepts only source field names in the answer-fields header value" do
      expect(described_class.parse("source_metadata")).to eq(["source_metadata"])
      expect(described_class.parse("source,source_metadata")).to contain_exactly("source", "source_metadata")

      # A name outside the two source fields would let a retry skip the check on a value it supplied.
      ["note", "bill_status", "source,note", "project_id", "", nil].each do |value|
        expect(described_class.parse(value)).to be_nil
      end
    end
  end

  context "more tests 3" do
    # "Follow-up work should rebuild omitted source values from the receipt's stored answer while still checking every value the retry supplies."
    it "takes only the named fields from the stored answer and keeps every supplied value and the key order" do
      first = { "note" => "First", "bill_status" => "billed", "source" => "cli", "source_metadata" => {}, "project_id" => 11 }
      answer = { "id" => 5, "note" => "First", "bill_status" => "billed", "source" => "cli", "source_metadata" => {} }
      retry_body = first.merge("source" => "automation", "source_metadata" => { "tool" => "runner" })

      rebuilt = described_class.rebuilt_body(retry_body, answer:, fields: %w[source source_metadata])
      expect(JSON.generate(rebuilt)).to eq(JSON.generate(first))

      changed_note = retry_body.merge("note" => "Other")
      rebuilt_changed = described_class.rebuilt_body(changed_note, answer:, fields: %w[source source_metadata])
      expect(rebuilt_changed.fetch("note")).to eq("Other")

      only_metadata = described_class.rebuilt_body(retry_body, answer:, fields: ["source_metadata"])
      expect(only_metadata.fetch("source")).to eq("automation")

      expect(described_class.rebuilt_body(retry_body, answer:, fields: [])).to be_nil
      expect(described_class.rebuilt_body(retry_body, answer: "not a hash", fields: ["source_metadata"])).to be_nil
      expect(described_class.rebuilt_body(retry_body, answer: { "id" => 5 }, fields: ["source_metadata"])).to be_nil
      expect(described_class.rebuilt_body({ "note" => "First" }, answer:, fields: ["source_metadata"])).to be_nil
    end
  end

  context "more tests 4" do
    # "Follow-up work should rebuild omitted source values from the receipt's stored answer while still checking every value the retry supplies."
    it "rebuilds only the named source fields from the stored answer and keeps the first body's key order" do
      first_body = { "project_id" => 11, "duration" => 45.0, "note" => "CLI edit", "source" => "cli", "source_metadata" => {} }
      retry_body = { "project_id" => 11, "duration" => 45.0, "note" => "CLI edit", "source" => "automation",
                     "source_metadata" => { "tool" => "runner" } }
      answer = first_body.merge("id" => 5, "bill_status" => "unbilled")

      rebuilt = described_class.rebuilt_body(retry_body, answer:, fields: %w[source source_metadata])

      expect(JSON.generate(rebuilt)).to eq(JSON.generate(first_body))
      expect(retry_body).to include("source" => "automation", "source_metadata" => { "tool" => "runner" })
    end
  end

  context "more tests 5" do
    # "Follow-up work should rebuild omitted source values from the receipt's stored answer while still checking every value the retry supplies."
    it "keeps every value the retry supplies outside the named fields and gives nil when nothing can be rebuilt" do
      answer = { "note" => "First", "source" => "cli", "source_metadata" => {} }
      retry_body = { "note" => "Changed", "source" => "manual", "source_metadata" => { "skill" => "other" } }

      rebuilt = described_class.rebuilt_body(retry_body, answer:, fields: %w[source_metadata])
      expect(rebuilt).to eq("note" => "Changed", "source" => "manual", "source_metadata" => {})

      expect(described_class.rebuilt_body(retry_body, answer:, fields: [])).to be_nil
      expect(described_class.rebuilt_body(retry_body, answer: { "note" => "First" }, fields: %w[source_metadata])).to be_nil
      expect(described_class.rebuilt_body(retry_body, answer: "not a hash", fields: %w[source_metadata])).to be_nil
      expect(described_class.rebuilt_body({ "note" => "Changed" }, answer:, fields: %w[source_metadata])).to be_nil
    end
  end

  context "more tests 6" do
    it "keeps a changed supplied note when rebuilding, so a different retry never digests to the first body" do
      first_body = { "note" => "First", "source" => "cli", "source_metadata" => {}, "project_id" => 11 }
      answer = { "id" => 5, "note" => "First", "source" => "cli", "source_metadata" => {} }
      retry_body = { "note" => "Other", "source" => "automation", "source_metadata" => { "tool" => "runner" },
                     "project_id" => 11 }

      rebuilt = described_class.rebuilt_body(retry_body, answer:, fields: %w[source source_metadata])

      # "Follow-up work should rebuild omitted source values from the receipt's stored answer while still checking every value the retry supplies."
      expect(rebuilt.fetch("note")).to eq("Other")
      expect(TimekeepingRules::RequestFingerprint.digest(rebuilt))
        .not_to eq(TimekeepingRules::RequestFingerprint.digest(first_body))
    end
  end

  context "more tests 7" do
    it "rebuilds nothing from an answer missing a named field or into a body missing it" do
      body = { "note" => "First", "source" => "cli", "source_metadata" => { "tool" => "runner" } }
      fields = %w[source_metadata]

      # An older stored answer that predates the field must give a miss, never a guessed match.
      expect(described_class.rebuilt_body(body, answer: { "id" => 5, "source" => "cli" }, fields:)).to be_nil
      expect(described_class.rebuilt_body(body, answer: "not a hash", fields:)).to be_nil
      expect(described_class.rebuilt_body(body, answer: { "source_metadata" => {} }, fields: [])).to be_nil
      expect(described_class.rebuilt_body({ "note" => "First" }, answer: { "source_metadata" => {} }, fields:)).to be_nil
    end
  end

  context "more tests 8" do
    it "refuses a header value that names any field other than the two source fields" do
      # A value that could pull note or bill_status from the stored answer would stop the retry's own values being checked.
      expect(described_class.parse("note")).to be_nil
      expect(described_class.parse("source,note")).to be_nil
      expect(described_class.parse("bill_status")).to be_nil
      expect(described_class.parse("")).to be_nil
      expect(described_class.parse("source_metadata")).to eq(["source_metadata"])
    end
  end
end
