# frozen_string_literal: true

require "rails_helper"

# "In the timekeeping state, no example in the regression list reaches FakeTimekeeping: every Timekeeping call
# goes through the regression adapter to the real Timekeeping app"
RSpec.describe "FakeTimekeeping guard during a live regression run", committed_data: true do
  it "building a FakeTimekeeping during a live run raises an error that carries no live URL, database URL or signing key" do
    live_url = "http://live-guard-secret-host.test:4917"
    database_url = "postgres://guard_user:guard-db-password@127.0.0.1/timekeeping_guard_test"
    signing_key = "guard-signing-key-material"
    adapter_base_url = "http://127.0.0.1:45992"
    adapter_token = "live-service-token-secret"
    allow(TimekeepingRegressionAdapter).to receive(:current)
      .and_return(double("live adapter instance", base_url: adapter_base_url, service_token: adapter_token))
    secrets = [live_url, "live-guard-secret-host", database_url, "guard-db-password", signing_key,
               adapter_base_url, "45992", adapter_token]

    # FakeEntryApiClient has no guard of its own: it answers through the FakeTimekeeping it is given, and
    # the adapter starts before any example runs, so every fake such a client could wrap hits the guard.
    builds = {
      fake: -> { TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key) },
      entry_api_client: lambda {
        TimekeepingContract::FakeEntryApiClient.new(
          timekeeping: TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key)
        )
      }
    }

    builds.each_value do |build|
      raised = nil
      with_timekeeping_env(
        Timekeeping::EntryApiClient::BASE_URL_ENV => live_url,
        Timekeeping::UserToken::PRIVATE_KEY_ENV => signing_key,
        "TIMEKEEPING_DATABASE_URL" => database_url
      ) do
        expect(&build).to raise_error(TimekeepingRegressionAdapterFakeGuard::FakeDuringLiveRunError, /live|regression/i) { |error|
          raised = error
        }
      end

      chain = []
      error = raised
      while error
        chain << error
        error = error.cause
      end
      chain.each do |link|
        secrets.each { |secret| expect(link.message).not_to include(secret) }
      end
    end
  end

  # Fake-backed specs outside a live run depend on the fake still building, so the guard
  # must fire only while the adapter is running.
  it "building a FakeTimekeeping with no live regression adapter running still works" do
    allow(TimekeepingRegressionAdapter).to receive(:current).and_return(nil)

    guard_fake = TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key)

    expect(guard_fake).to be_a(TimekeepingContract::FakeTimekeeping)
  end

  # The guard must read the adapter at construction time, not cache a value from load time.
  it "R8 the guard follows the adapter: a fake builds once the adapter stops, and fails again when it runs" do
    running = double("live instance")
    allow(TimekeepingRegressionAdapter).to receive(:current).and_return(nil, running)

    stopped_fake = TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key)
    expect(stopped_fake).to be_a(TimekeepingContract::FakeTimekeeping)

    expect do
      TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key)
    end.to raise_error(StandardError)
  end
end
