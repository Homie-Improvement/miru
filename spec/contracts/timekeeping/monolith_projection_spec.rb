# frozen_string_literal: true

require "rails_helper"
require_relative "entry_snapshot_examples"
require_relative "idempotency_examples"

# Runs the snapshot contract groups against the monolith's real projection
# endpoint, POST /internal/v1/timekeeping/entry-snapshots.
#
# The monolith holds exactly one background service identity,
# TIMEKEEPING_SERVICE_TOKEN, bound to no company (docs/architecture/timekeeping-soa.md
# section 11.2, line 1002), so it includes the groups with service_identities: :single:
# the examples that need a second, a company-bound or a non-delivering service
# identity are not defined for it, and the fakes and Timekeeping still run them.
# Nothing here is skipped: section 13's proof needs the 12.3 suite green with
# nothing skipped (#26). The monolith signs user tokens, so its signing key is
# set, as in the runtime, and a verified user token is forbidden.
RSpec.describe "The monolith's entry snapshot endpoint under the Timekeeping contracts" do
  let(:timekeeping_client) { TimekeepingContract::MonolithClient.new }
  let(:timekeeping_arrange) { TimekeepingContract::MonolithArrange.new(private_key: timekeeping_key_pair) }

  around do |example|
    with_timekeeping_env(Timekeeping::UserToken::PRIVATE_KEY_ENV, timekeeping_key_pair.to_pem) do
      with_timekeeping_service_token { example.run }
    end
  end

  describe "the snapshot endpoint" do
    it_behaves_like "timekeeping entry snapshot endpoint", service_identities: :single
  end

  describe "the idempotency contract for snapshot deliveries" do
    it_behaves_like "timekeeping idempotency contract", contracts: [:entry_snapshots], service_identities: :single
  end
end

RSpec.describe "The monolith's entry snapshot contract run" do
  # "The 12.3 contract suite is green with nothing skipped after each restart" (#26)
  it "defines its snapshot and idempotency examples with nothing skipped or pending, and none that needs a second service identity" do
    this_file = File.expand_path(__FILE__)
    groups = RSpec.world.example_groups.select do |group|
      File.expand_path(group.metadata[:file_path].to_s) == this_file && group != self.class
    end
    examples = groups.flat_map(&:descendants).flat_map(&:examples)

    expect(examples.size).to be > 10
    skipped = examples.filter_map do |example|
      example.full_description if example.metadata[:skip] || example.metadata[:pending]
    end
    expect(skipped).to eq([])
    expect(examples.map(&:description)).to include("refuses a caller with no credential or a user token and applies nothing")
    expect(examples.map(&:description)).not_to include(
      "refuses a service without the deliver operation and applies nothing",
      "refuses a service bound to one company that delivers another company's snapshots",
      "does not match the same key and batch from another service"
    )
  end
end
