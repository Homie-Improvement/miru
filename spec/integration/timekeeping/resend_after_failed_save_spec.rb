# frozen_string_literal: true

require "rails_helper"
require "json"
require "net/http"
require "securerandom"

# A live proof that a save which fails at the monolith but still commits in
# Timekeeping, and is then re-sent the way its client re-sends it, leaves one
# stored entry per logical save on every client path.
#
# Twenty writers start at once against the running monolith, more than its
# thread total, while the test holds Timekeeping's outbox lock. Every
# Timekeeping entry write takes that lock just before its outbox insert and
# keeps its transaction open until it gets it, so each forwarded create waits
# past the monolith's answer timeout (Timekeeping::EntryApiClient::
# TIMEOUT_SECONDS) and is answered 503 while its write is still pending. Once
# every first try has been answered, the lock is released and the pending
# writes commit. Each failed save is then re-sent:
#
# - web form: Save clicked again, which resends the key the form holds for
#   that draft (app/javascript/src/apis/saveKeys.ts);
# - CLI: the same command run again, the same body with no key;
# - MCP: the same tool call made again in process, with no tool key;
# - API without a key: the same body again;
# - API with a key: the same body under the same key.
#
# The :integrated_runtime tag skips the example unless the live flag is set
# (spec/support/timekeeping/integrated_runtime.rb), and a skip is not a pass.
RSpec.describe "Timekeeping re-sent failed saves", :integrated_runtime, :two_tenant_seed, committed_data: true,
                                                    owner_state: "timekeeping" do
  # Timekeeping::WriteSteps::OUTBOX_LOCK_KEY in
  # timekeeping/app/services/timekeeping/write_steps.rb. A session-level lock
  # on the same key blocks every writer's transaction-level lock.
  let(:resend_outbox_lock_key) { 2_026_034_001 }
  let(:resend_saves_per_path) { 4 }
  let(:resend_paths) { %i[web_form cli mcp api_without_key api_with_key] }
  # A queued first try can wait behind several held ones in the monolith's
  # few threads, each held past the answer timeout, so the test's own client
  # waits much longer than the monolith does.
  let(:resend_read_timeout_seconds) { 180 }
  let(:resend_max_attempts) { 5 }
  let(:resend_settle_deadline_seconds) { 90 }
  # Every note of this run starts with it, so one query reads all their entries.
  let(:resend_note_prefix) { "resend #{SecureRandom.hex(4)} " }

  # The in-process MCP call reaches Timekeeping on 127.0.0.1, and the HTTP
  # writers reach the runtime's monolith there too.
  around do |example|
    WebMock.disable_net_connect!(allow_localhost: true)
    example.run
  ensure
    # Back to the suite default (spec/rails_helper.rb), so no later spec may reach localhost.
    WebMock.disable_net_connect!
  end

  it "stores one entry per logical save on the web form, CLI, MCP and API paths when each failed save is re-sent" do
    company = fork_and_leaf
    owner = User.with_role(:owner, company).find_by!(current_workspace_id: company.id)
    project = Project.kept.joins(:client).where(clients: { company_id: company.id }, billable: true).order(:id).first!
    cli_token = CliSession.issue_for(user: owner, company:).last

    with_live_handoff_integrations(@integrated_runtime) do
      resend_advance_entry_ids
      saves = resend_paths.flat_map do |path|
        Array.new(resend_saves_per_path) do |index|
          resend_save(path, note: "#{resend_note_prefix}#{path} #{index}", owner:, project:, cli_token:)
        end
      end
      expect(saves.size).to eq(20)

      resend_with_timekeeping_database do |timekeeping|
        first_answers = resend_first_tries_held(timekeeping, saves)
        stored_before_resend = resend_settled_counts(timekeeping, company, saves)

        # "Each try answered `503` (a few `500`) while it committed in Timekeeping."
        resend_paths.each do |path|
          failed_and_committed = saves.select do |save|
            save.fetch(:path) == path && resend_failed?(first_answers.fetch(save.fetch(:note))) &&
              stored_before_resend.fetch(save.fetch(:note)).positive?
          end
          expect(failed_and_committed).not_to be_empty,
                                               "#{path}: no save answered 5xx while its write committed, so nothing was tested"
        end

        original_keys = resend_original_forwarded_keys(company, saves)
        last_answers = saves.to_h { |save| [save.fetch(:note), resend_until_success(save)] }
        # Readings that stop changing do not prove a queued first try has
        # finished; its receipt does.
        resend_wait_for_receipts(timekeeping, company, original_keys)
        stored_ids = resend_settled_ids(timekeeping, company, saves)

        # "a save that is re-sent after a failed answer stores ONE entry, whichever client sends it"
        saves.each do |save|
          note = save.fetch(:note)
          answer = last_answers.fetch(note)
          expect(resend_final_statuses(save)).to include(answer.fetch(:status)),
                                                 "#{note}: the re-send answered #{answer.fetch(:status)}"
          expect(stored_ids.fetch(note).size).to eq(1), "#{note}: stored #{stored_ids.fetch(note).size} entries"
          # "A re-send under the same `Idempotency-Key` still replays its first answer."
          expect(answer.fetch(:entry_id)).to eq(stored_ids.fetch(note).first),
                                             "#{note}: the re-send answered another entry than the one stored"
        end
      end
    end
  end

  # One logical save: how its client sends it, and its note, which no other
  # save in the run shares, so the stored entries are counted by note.
  def resend_save(path, note:, owner:, project:, cli_token:)
    web_headers = { "X-Auth-Email" => owner.email, "X-Auth-Token" => owner.token }
    web_body = {
      project_id: project.id, user_id: owner.id,
      timesheet_entry: { duration: 30, work_date: Date.current.iso8601, note:, bill_status: "unbilled" }
    }
    cli_body = {
      timesheet_entry: { project_id: project.id, duration_minutes: 30, work_date: Date.current.iso8601, note:,
                         bill_status: "unbilled" }
    }
    sends = {
      web_form: { route: "/api/v1/timesheet_entry", headers: web_headers.merge("Idempotency-Key" => SecureRandom.uuid),
                  body: web_body },
      cli: { route: "/api/v1/cli/timesheet_entries", headers: cli_auth_headers(cli_token), body: cli_body },
      mcp: { mcp: { project_id: project.id, duration_minutes: 30, work_date: Date.current.iso8601, note:,
                    server_context: { authorization: cli_token } } },
      api_without_key: { route: "/api/v1/timesheet_entry", headers: web_headers, body: web_body },
      api_with_key: { route: "/api/v1/mobile/timesheet_entries",
                      headers: web_headers.merge("Idempotency-Key" => "api-#{note.parameterize}"), body: web_body }
    }
    { path:, note:, **sends.fetch(path) }
  end

  # Sends every save's first try at once while the outbox lock is held, and
  # releases the lock only after every first try has been answered, so no
  # first try can see its own write commit. Returns each note's answer.
  def resend_first_tries_held(timekeeping, saves)
    timekeeping.exec_params("SELECT pg_advisory_lock($1)", [resend_outbox_lock_key])
    begin
      threads = saves.map { |save| [save.fetch(:note), resend_thread(save)] }
      threads.to_h { |note, thread| [note, thread.value] }
    ensure
      stop_committed_data_threads(*threads&.map(&:last))
      timekeeping.exec_params("SELECT pg_advisory_unlock($1)", [resend_outbox_lock_key])
    end
  end

  # The MCP tool runs in this process, so its thread leases its own pooled
  # connection; an HTTP writer needs none.
  def resend_thread(save)
    return committed_data_thread { resend_send(save) } if save.key?(:mcp)

    Thread.new { resend_send(save) }
  end

  # Re-sends until an answer the client would not retry: a success, or, for a
  # save sent without a key, the 409 matches_earlier_save that names the entry
  # an earlier failed try already stored.
  def resend_until_success(save)
    answer = nil
    resend_max_attempts.times do
      answer = resend_send(save)
      break if resend_final_statuses(save).include?(answer.fetch(:status))
    end
    answer
  end

  # A keyless save's re-send cannot be told from a second identical save, so
  # it is answered 409 with the stored entry's id instead of a success.
  def resend_final_statuses(save)
    save[:headers]&.key?("Idempotency-Key") ? [200] : [200, 409]
  end

  def resend_failed?(answer)
    status = answer.fetch(:status)
    status.nil? || status.between?(500, 599)
  end

  # Returns { status:, entry_id: }. A status of nil means no answer arrived.
  def resend_send(save)
    return resend_send_mcp(save.fetch(:mcp)) if save.key?(:mcp)

    uri = URI.join(@integrated_runtime.monolith_url, save.fetch(:route))
    request = Net::HTTP::Post.new(uri)
    { "Content-Type" => "application/json", "Accept" => "application/json" }.merge(save.fetch(:headers))
                                                                           .each { |name, value| request[name] = value }
    # The same bytes on every try: a re-sent body is the body the client sent first.
    request.body = JSON.generate(save.fetch(:body))
    response = Net::HTTP.start(uri.host, uri.port, read_timeout: resend_read_timeout_seconds) do |http|
      # Net::HTTP would resend a dropped request on its own; every try here is one the test counts.
      http.max_retries = 0
      http.request(request)
    end
    { status: Integer(response.code, 10), entry_id: resend_entry_id(response.body) }
  rescue Net::ReadTimeout
    { status: nil, entry_id: nil }
  end

  def resend_send_mcp(arguments)
    response = MCP::Miru::Tools::TimeCreateTool.call(**arguments)
    payload = JSON.parse(response.content.first.fetch(:text))
    data = payload["data"]
    { status: payload["status"], entry_id: data.is_a?(Hash) ? data.dig("entry", "id") || data["stored_entry_id"] : nil }
  end

  # The created or replayed entry's id, or the stored entry a 409
  # matches_earlier_save names.
  def resend_entry_id(body)
    parsed = JSON.parse(body.to_s)
    parsed.is_a?(Hash) ? parsed.dig("entry", "id") || parsed["stored_entry_id"] : nil
  rescue JSON::ParserError
    nil
  end

  # Each note's stored entry count once Timekeeping has finished the writes
  # still in flight.
  def resend_settled_counts(timekeeping, company, saves)
    resend_settled_ids(timekeeping, company, saves).transform_values(&:size)
  end

  # Each note's stored entry ids, read once three readings a second apart
  # agree. A first try the monolith gave up on can still be queued in
  # Timekeeping after the lock is released, and it commits or replays later.
  def resend_settled_ids(timekeeping, company, saves)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + resend_settle_deadline_seconds
    readings = []
    loop do
      readings = [*readings.last(2), resend_stored_ids(timekeeping, company, saves)]
      return readings.last if readings.size == 3 && readings.uniq.size == 1

      if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        raise "Timekeeping's stored entries did not settle within #{resend_settle_deadline_seconds}s"
      end

      sleep 1
    end
  end

  # The keys the monolith forwarded for the first tries that may still be
  # running in Timekeeping: each client's own Idempotency-Key, and for a
  # keyless save the key the monolith kept after its failed answer. A first
  # try the monolith answered with success released its kept key, and that
  # answer already proves its write finished.
  def resend_original_forwarded_keys(company, saves)
    client_keys = saves.filter_map { |save| save[:headers]&.fetch("Idempotency-Key", nil) }
    kept_keys = ApplicationRecord.connection.select_values(
      ApplicationRecord.sanitize_sql_array(
        ["SELECT key FROM timekeeping_pending_create_keys WHERE company_id = ?", company.id]
      )
    )
    (client_keys + kept_keys).map do |key|
      Timekeeping::EntryWriteClient.idempotency_key(request_id: key, operation: "create")
    end
  end

  # Waits until Timekeeping stores a receipt for every forwarded key. A first
  # try still queued in Timekeeping stores its own receipt when it finishes,
  # or replays the receipt its re-send stored under the same key, so once
  # every key has one no first try is left to write a later entry.
  def resend_wait_for_receipts(timekeeping, company, forwarded_keys)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + resend_settle_deadline_seconds
    loop do
      stored = timekeeping.exec_params(
        "SELECT key FROM idempotency_receipts WHERE company_id = $1", [company.id]
      ).column_values(0)
      missing = forwarded_keys - stored
      return if missing.empty?

      if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        raise "Timekeeping stored no receipt for #{missing.size} first tries within #{resend_settle_deadline_seconds}s"
      end

      sleep 1
    end
  end

  def resend_stored_ids(timekeeping, company, saves)
    notes = saves.map { |save| save.fetch(:note) }
    rows = timekeeping.exec_params(
      "SELECT note, id FROM entries WHERE company_id = $1 AND discarded_at IS NULL AND starts_with(note, $2) ORDER BY id",
      [company.id, resend_note_prefix]
    ).values
    notes.index_with { |note| rows.filter_map { |row_note, id| Integer(id, 10) if row_note == note } }
  end

  # Moves Timekeeping's entry id sequence above every monolith entry id, so an
  # entry created here never takes the id of a seeded projection row.
  def resend_advance_entry_ids
    highest = TimesheetEntry.unscoped.maximum(:id)
    store = Timekeeping::Handoff::TimekeepingStore.new(
      base_url: @integrated_runtime.timekeeping_url, token: @integrated_runtime.credentials.service_token
    )
    expect(store.advance_entry_id_sequence(above: highest)).to be > highest
  end

  def resend_with_timekeeping_database
    url = ENV.fetch(TimekeepingDatabaseReset::DATABASE_URL_KEY)
    TestDatabaseGuard.require_test_database_url!(url)
    connection = TimekeepingDatabaseReset.connect(url, TimekeepingDatabaseReset.database_name(url))
    yield connection
  ensure
    connection&.close
  end
end
