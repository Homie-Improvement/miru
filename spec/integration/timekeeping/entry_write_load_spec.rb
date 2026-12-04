# frozen_string_literal: true

require "rails_helper"
require "json"
require "net/http"
require "securerandom"

# The monolith runs as shipped in render.yaml: 2 Puma workers of 5 threads each.
RSpec.describe "Timekeeping entry writes under concurrent load", :integrated_runtime, :two_tenant_seed,
               committed_data: true, owner_state: "timekeeping",
               monolith_env: { "WEB_CONCURRENCY" => "2", "RAILS_MAX_THREADS" => "5" } do
  around do |example|
    WebMock.disable_net_connect!(allow_localhost: true)
    example.run
  ensure
    WebMock.disable_net_connect!
  end

  it "answers every create of 32 concurrent writers making 10 creates each with 2xx and stores exactly as many entries as 2xx answers" do
    writers = 32
    creates_per_writer = 10
    note_prefix = "load #{SecureRandom.hex(4)} "
    company = fork_and_leaf
    owner = User.with_role(:owner, company).find_by!(current_workspace_id: company.id)
    project = Project.kept.joins(:client).where(clients: { company_id: company.id }, billable: true).order(:id).first!
    statuses = Queue.new

    with_live_handoff_integrations(@integrated_runtime) do
      highest = TimesheetEntry.unscoped.maximum(:id)
      Timekeeping::Handoff::TimekeepingStore.new(
        base_url: @integrated_runtime.timekeeping_url, token: @integrated_runtime.credentials.service_token
      ).advance_entry_id_sequence(above: highest)

      threads = Array.new(writers) do |writer|
        Thread.new do
          creates_per_writer.times do |index|
            note = "#{note_prefix}#{writer}-#{index}"
            uri = URI.join(@integrated_runtime.monolith_url, "/api/v1/mobile/timesheet_entries")
            request = Net::HTTP::Post.new(uri)
            request["Content-Type"] = "application/json"
            request["Accept"] = "application/json"
            request["X-Auth-Email"] = owner.email
            request["X-Auth-Token"] = owner.token
            request["Idempotency-Key"] = "load-#{SecureRandom.uuid}"
            request.body = JSON.generate(
              project_id: project.id, user_id: owner.id,
              timesheet_entry: { duration: 30, work_date: Date.current.iso8601, note:, bill_status: "unbilled" }
            )
            # The client waits far longer than the monolith's own 5 s forward timeout, so the monolith's
            # answer, not this client, decides every status.
            response = Net::HTTP.start(uri.host, uri.port, read_timeout: 180) do |http|
              http.max_retries = 0
              http.request(request)
            end
            statuses << Integer(response.code, 10)
          end
        end
      end
      threads.each(&:join)

      answered = Array.new(statuses.size) { statuses.pop }
      successes = answered.count { |status| (200..299).cover?(status) }

      url = ENV.fetch(TimekeepingDatabaseReset::DATABASE_URL_KEY)
      TestDatabaseGuard.require_test_database_url!(url)
      timekeeping = TimekeepingDatabaseReset.connect(url, TimekeepingDatabaseReset.database_name(url))
      begin
        # A write the monolith gave up on can still commit in Timekeeping later, so the count is read
        # once three readings a second apart agree.
        readings = []
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 90
        loop do
          count = Integer(timekeeping.exec_params(
            "SELECT count(*) FROM entries WHERE company_id = $1 AND discarded_at IS NULL AND starts_with(note, $2)",
            [company.id, note_prefix]
          ).getvalue(0, 0), 10)
          readings = [*readings.last(2), count]
          break if readings.size == 3 && readings.uniq.size == 1
          raise "stored entries did not settle within 90s" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

          sleep 1
        end
        stored = readings.last

        # "At the shipped settings (`WEB_CONCURRENCY=2`, `RAILS_MAX_THREADS=5`), 32 concurrent writers each making 10 creates all get 2xx answers, and the entries stored equal the 2xx answers."
        expect(answered.size).to eq(writers * creates_per_writer)
        expect(answered.tally).to eq({ 201 => writers * creates_per_writer }).or(satisfy { successes == answered.size })
        expect(successes).to eq(writers * creates_per_writer)
        # "A check runs that load and compares stored entries with 2xx answers."
        expect(stored).to eq(successes)
      ensure
        timekeeping.close
      end
    end
  end
end
