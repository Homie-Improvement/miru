# frozen_string_literal: true

require "rails_helper"
require "json"
require "net/http"
require "securerandom"
require "yaml"

# A live proof that entry writes keep their answers when more writes are in
# flight than the monolith has web threads. Timekeeping reads each write's
# reference facts from the monolith's own reference listener, so a web thread
# waiting on a forwarded write never holds the thread that read needs.
#
# The demo monolith must run at the shipped capacity from render.yaml; the CI
# step sets WEB_CONCURRENCY and RAILS_MAX_THREADS, and the runtime forwards
# them to the monolith web process. The :integrated_runtime tag skips the
# example unless the live flag is set (spec/support/timekeeping/integrated_runtime.rb),
# and a skip is not a pass.
RSpec.describe "Timekeeping entry writes beyond the monolith's web threads", :integrated_runtime, :two_tenant_seed,
               committed_data: true, owner_state: "timekeeping" do
  let(:load_capacity_keys) { %w[WEB_CONCURRENCY RAILS_MAX_THREADS] }
  let(:load_writer_counts) { [20, 32] }
  let(:load_creates_per_writer) { 10 }
  # Far above the monolith's 5 s forward timeout, so a write the monolith
  # gives up on is seen as its 503, not as this client's own timeout.
  let(:load_read_timeout_seconds) { 120 }
  let(:load_settle_deadline_seconds) { 90 }

  # The HTTP writers reach the runtime's monolith on 127.0.0.1.
  around do |example|
    WebMock.disable_net_connect!(allow_localhost: true)
    example.run
  ensure
    # Back to the suite default (spec/rails_helper.rb), so no later spec may reach localhost.
    WebMock.disable_net_connect!
  end

  it "answers every create 2xx and stores exactly as many entries as 2xx answers at 20 and 32 writers on the shipped settings" do
    expect(ENV.to_h.slice(*load_capacity_keys)).to eq(load_shipped_settings.slice(*load_capacity_keys)),
                                                   "the runtime must run at the shipped render.yaml settings"

    company = fork_and_leaf
    owner = User.with_role(:owner, company).find_by!(current_workspace_id: company.id)
    project = Project.kept.joins(:client).where(clients: { company_id: company.id }, billable: true).order(:id).first!

    with_live_handoff_integrations(@integrated_runtime) do
      load_advance_entry_ids
      load_with_timekeeping_database do |timekeeping|
        load_writer_counts.each do |writers|
          prefix = "load #{writers} #{SecureRandom.hex(4)} "
          statuses, peak_in_flight = load_run(writers, prefix:, owner:, project:)
          answered = statuses.count { |status| load_success?(status) }
          stored = load_settled_count(timekeeping, company, prefix)

          # "At the shipped settings (`WEB_CONCURRENCY=2`, `RAILS_MAX_THREADS=5`), 20 and 32 writers in flight at
          # once, each making 10 creates, all get 2xx answers, and the entries stored equal the 2xx answers."
          expect(peak_in_flight).to eq(writers), "#{writers} writers: at most #{peak_in_flight} creates were in flight"
          expect(answered).to eq(writers * load_creates_per_writer),
                              "#{writers} writers: non-2xx answers #{statuses.reject { |s| load_success?(s) }.tally}"
          expect(stored).to eq(answered), "#{writers} writers: stored #{stored}, answered 2xx #{answered}"
        end
      end
    end
  end

  # The miru-shared values render.yaml ships, keyed by name.
  def load_shipped_settings
    YAML.safe_load_file(Rails.root.join("render.yaml"), aliases: true)
        .fetch("envVarGroups").find { |group| group.fetch("name") == "miru-shared" }
        .fetch("envVars").to_h { |pair| [pair.fetch("key"), pair["value"]] }
  end

  # Holds every writer until all of them have started, then releases them
  # together; each sends its creates one after another. Returns every answer's
  # status (nil where no answer arrived) and the most creates in flight at one
  # time. When one writer raises, the others are stopped before its error
  # leaves, so no writer keeps sending while the example cleans up its data.
  def load_run(writers, prefix:, owner:, project:)
    ready = Queue.new
    start = Queue.new
    lock = Mutex.new
    in_flight = 0
    peak_in_flight = 0
    threads = Array.new(writers) do |writer|
      Thread.new do
        ready << writer
        start.pop
        Array.new(load_creates_per_writer) do |index|
          lock.synchronize do
            in_flight += 1
            peak_in_flight = [peak_in_flight, in_flight].max
          end
          begin
            load_create(note: "#{prefix}#{writer} #{index}", owner:, project:)
          ensure
            lock.synchronize { in_flight -= 1 }
          end
        end
      end
    end
    writers.times { ready.pop }
    writers.times { start << true }
    [threads.flat_map(&:value), peak_in_flight]
  ensure
    threads&.each do |thread|
      thread.kill
      thread.join
    rescue StandardError
      # Join re-raises the writer's own error; the first one is already leaving load_run.
      nil
    end
  end

  def load_create(note:, owner:, project:)
    uri = URI.join(@integrated_runtime.monolith_url, "/api/v1/timesheet_entry")
    request = Net::HTTP::Post.new(uri)
    { "Content-Type" => "application/json", "Accept" => "application/json", "X-Auth-Email" => owner.email,
      "X-Auth-Token" => owner.token, "Idempotency-Key" => SecureRandom.uuid }.each { |name, value| request[name] = value }
    request.body = JSON.generate(
      project_id: project.id, user_id: owner.id,
      timesheet_entry: { duration: 30, work_date: Date.current.iso8601, note:, bill_status: "unbilled" }
    )
    Net::HTTP.start(uri.host, uri.port, read_timeout: load_read_timeout_seconds) do |http|
      # Net::HTTP would resend a dropped request on its own; every create here is one the test counts.
      http.max_retries = 0
      Integer(http.request(request).code, 10)
    end
  rescue Net::ReadTimeout
    nil
  end

  def load_success?(status)
    status&.between?(200, 299) || false
  end

  # The raw count of stored entries with this level's note prefix, read once
  # three readings a second apart agree. There is no DISTINCT, so a duplicate
  # or a write that committed without a 2xx answer shows in the count.
  def load_settled_count(timekeeping, company, prefix)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + load_settle_deadline_seconds
    readings = []
    loop do
      readings = [*readings.last(2), load_stored_count(timekeeping, company, prefix)]
      return readings.last if readings.size == 3 && readings.uniq.size == 1

      if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        raise "Timekeeping's stored entries did not settle within #{load_settle_deadline_seconds}s"
      end

      sleep 1
    end
  end

  def load_stored_count(timekeeping, company, prefix)
    Integer(timekeeping.exec_params(
      "SELECT COUNT(*) FROM entries WHERE company_id = $1 AND starts_with(note, $2)", [company.id, prefix]
    ).getvalue(0, 0), 10)
  end

  # Moves Timekeeping's entry id sequence above every monolith entry id, so an
  # entry created here never takes the id of a seeded projection row.
  def load_advance_entry_ids
    highest = TimesheetEntry.unscoped.maximum(:id)
    store = Timekeeping::Handoff::TimekeepingStore.new(
      base_url: @integrated_runtime.timekeeping_url, token: @integrated_runtime.credentials.service_token
    )
    expect(store.advance_entry_id_sequence(above: highest)).to be > highest
  end

  def load_with_timekeeping_database
    url = ENV.fetch(TimekeepingDatabaseReset::DATABASE_URL_KEY)
    TestDatabaseGuard.require_test_database_url!(url)
    connection = TimekeepingDatabaseReset.connect(url, TimekeepingDatabaseReset.database_name(url))
    yield connection
  ensure
    connection&.close
  end
end
