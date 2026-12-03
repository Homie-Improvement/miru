# frozen_string_literal: true

require "digest"
require "json"
require_relative "../spec_helper"

RSpec.describe TimekeepingRules::RequestFingerprint do
  # "A same-values retry of a non-legacy write whose receipt was stored by the other owner (Timekeeping::LocalOwner vs Timekeeping's EntryWriter) returns the stored answer instead of a 422 key-reused refusal, because both compute the same fingerprint."
  it "hashes the request values exactly as serialized, key order included, so both owners agree byte for byte" do
    values = { "user_id" => 7, "project_id" => 11, "fields" => { "note" => "x" } }
    serialized = '{"user_id":7,"project_id":11,"fields":{"note":"x"}}'

    expect(described_class.digest(values)).to eq(Digest::SHA256.hexdigest(serialized))
    expect(described_class.digest(values)).to match(/\A[0-9a-f]{64}\z/)
    # The local owner's receipts already hold this exact digest, so a reordered
    # serialization would turn every stored receipt into a key-reused refusal.
    expect(described_class.digest(values.to_a.reverse.to_h)).not_to eq(described_class.digest(values))
    expect(described_class::HEADER).to eq("Idempotency-Fingerprint")
    expect(described_class::FORMAT).to match("a" * 64)
    ["A" * 64, "a" * 63, "a" * 65, "", "g" * 64].each do |bad|
      expect(described_class::FORMAT).not_to match(bad)
    end
  end
end
