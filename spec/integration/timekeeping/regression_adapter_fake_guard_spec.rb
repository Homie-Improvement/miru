require "rails_helper"

RSpec.describe "FakeTimekeeping guard during a live regression run" do
  it "building a FakeTimekeeping during a live run raises an error that carries no live URL, database URL or signing key" do
    live_url = "http://live-guard-secret-host.test:4917"
    database_url = "postgres://guard_user:guard-db-password@127.0.0.1/timekeeping_guard_test"
    signing_key = "guard-signing-key-material"
    allow(TimekeepingRegressionAdapter).to receive(:current).and_return(double("live regression adapter"))

    raised = nil
    with_timekeeping_env(
      Timekeeping::EntryApiClient::BASE_URL_ENV => live_url,
      Timekeeping::UserToken::PRIVATE_KEY_ENV => signing_key,
      "TIMEKEEPING_DATABASE_URL" => database_url
    ) do
      # "In the timekeeping state, no example in the regression list reaches FakeTimekeeping: every Timekeeping call
      # goes through the regression adapter to the real Timekeeping app"
      expect do
        TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key)
      end.to raise_error { |error| raised = error }
    end

    expect(raised).not_to be_nil
    chain = []
    error = raised
    while error
      chain << error
      error = error.cause
    end
    chain.each do |link|
      [live_url, "live-guard-secret-host", database_url, "guard-db-password", signing_key].each do |secret|
        expect(link.message).not_to include(secret)
      end
    end
  end
end

require "rails_helper"

RSpec.describe "FakeTimekeeping guard during a live regression run" do
  # "In the timekeeping state, no example in the regression list reaches FakeTimekeeping: every
  # Timekeeping call goes through the regression adapter to the real Timekeeping app"
  it "building a FakeTimekeeping while the live regression adapter runs raises without exposing the live address" do
    guard_live_base_url = "http://127.0.0.1:4987"
    allow(TimekeepingRegressionAdapter).to receive(:current)
      .and_return(double("live adapter instance", base_url: guard_live_base_url))

    expect { TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key) }
      .to raise_error(StandardError, /live|regression/i) { |error| expect(error.message).not_to include(guard_live_base_url) }
  end
end

require "rails_helper"

RSpec.describe "FakeTimekeeping guard during a live regression run" do
  # Fake-backed specs outside a live run depend on the fake still building, so the guard
  # must fire only while the adapter is running.
  it "building a FakeTimekeeping with no live regression adapter running still works" do
    allow(TimekeepingRegressionAdapter).to receive(:current).and_return(nil)

    guard_fake = TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key)

    expect(guard_fake).to be_a(TimekeepingContract::FakeTimekeeping)
    expect(TimekeepingContract::FakeTimekeeping.ancestors.first(3).map(&:to_s).grep(/Guard/i)).not_to be_empty
  end
end

require "rails_helper"

RSpec.describe "FakeEntryApiClient while the live regression adapter runs" do
  # "In the timekeeping state, no example in the regression list reaches FakeTimekeeping: every Timekeeping call
  # goes through the regression adapter to the real Timekeeping app"
  it "a fake entry API client cannot be built to answer Timekeeping calls while the live regression adapter runs" do
    live = instance_double(TimekeepingLiveInstance, base_url: "http://127.0.0.1:45992")
    allow(TimekeepingRegressionAdapter).to receive(:current).and_return(live)

    expect do
      TimekeepingContract::FakeEntryApiClient.new(timekeeping: TimekeepingContract::FakeTimekeeping.new)
    end.to raise_error(StandardError) { |error| expect(error.message).not_to include("45992") }
  end
end

require "rails_helper"

RSpec.describe "TimekeepingContract::FakeTimekeeping under the live regression adapter" do
  # "In the timekeeping state, no example in the regression list reaches FakeTimekeeping: every Timekeeping call
  # goes through the regression adapter to the real Timekeeping app"
  it "R8 a FakeTimekeeping built while the live adapter is running raises, and its error carries no live URL or token" do
    live_url = "http://127.0.0.1:45991"
    live_token = "live-service-token-secret"
    live_instance = double("live instance", base_url: live_url, service_token: live_token)
    allow(TimekeepingRegressionAdapter).to receive(:current).and_return(live_instance)

    expect do
      TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key)
    end.to raise_error(StandardError) { |error|
      expect(error.message).not_to include(live_url)
      expect(error.message).not_to include(live_token)
    }
  end
end

require "rails_helper"

RSpec.describe "TimekeepingContract::FakeTimekeeping under the live regression adapter" do
  # "In the timekeeping state, no example in the regression list reaches FakeTimekeeping: every Timekeeping call
  # goes through the regression adapter to the real Timekeeping app"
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
