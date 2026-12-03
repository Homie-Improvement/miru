# frozen_string_literal: true

require "json"
require "securerandom"

# Real-client steps for the section 12.5 end-to-end cases and the AC1 journey
# of docs/architecture/timekeeping-soa.md, run against the live demo runtime
# (spec/support/timekeeping/integrated_runtime.rb). Every write goes over HTTP
# to the running monolith through the client it names: the web API, the CLI
# API, or an MCP tool through POST /mcp. Reads of the entries' locked and
# billed state go to the store that owns the entries in the current handoff
# state, because no monolith reply carries locked.
#
# Ownership is one global row, so the specs arrange both seeded companies,
# make each handoff once, and only then act on and assert each company.
module TimekeepingJourney
  # One acting user of a company: who signs the requests, the billable
  # project their entries go on, and the bearer token their MCP calls carry.
  Actor = Data.define(:company, :user, :project, :mcp_token)

  CLIENTS = %i[web cli mcp].freeze
  MCP_HEADERS = {
    "Accept" => "application/json, text/event-stream",
    "MCP-Protocol-Version" => "2025-03-26",
    "MCP-Method" => "tools/call"
  }.freeze
  MCP_TOOLS = { create: "miru.time.create", update: "miru.time.update", delete: "miru.time.delete" }.freeze
  # The store that owns the entries, by the ownership row's owner and
  # monolith_store (app/models/timekeeping_ownership.rb).
  STORES = {
    %w[monolith legacy] => :legacy,
    %w[monolith prepared] => :prepared,
    %w[timekeeping legacy] => :timekeeping,
    %w[timekeeping prepared] => :timekeeping
  }.freeze
  # The projection is filled by the runtime's relay on its own schedule.
  WAIT_SECONDS = 90
  POLL_SECONDS = 0.5
  ON_ANOTHER_INVOICE = "entry is on another invoice"

  # The oldest owner or admin of the company who can sign requests with the
  # X-Auth-Email and X-Auth-Token headers, on the oldest kept billable project
  # with a client. The MCP token is a CLI session written to the committed
  # database the runtime reads.
  def journey_owner(company)
    user = company.users.order(:id).find do |candidate|
      candidate.token.present? && candidate.current_workspace_id == company.id && candidate.employed_at?(company.id) &&
        (candidate.has_role?(:owner, company) || candidate.has_role?(:admin, company))
    end || raise("#{company.name} has no seeded owner or admin with an API token")
    project = Project.kept.joins(:client).where(clients: { company_id: company.id }, billable: true).order(:id).first ||
              raise("#{company.name} has no seeded billable project")
    Actor.new(company:, user:, project:, mcp_token: CliSession.issue_for(user:, company:).last)
  end

  # The first employee of the company on one of its billable projects, as
  # section_9_3_spec.rb picks one. Employees never call MCP here.
  def journey_employee(company)
    billable = company.projects.kept.where(billable: true)
    company.users.with_role(:employee, company).order(:id).each do |user|
      next if user.token.blank? || user.current_workspace_id != company.id

      project = billable.joins(:project_members).where(project_members: { user_id: user.id }).order(:id).first
      return Actor.new(company:, user:, project:, mcp_token: nil) if project
    end
    raise "#{company.name} has no employee with an API token on a billable project"
  end

  def journey_request(actor, method, path, body: nil, headers: {})
    LiveHandoff.send_request(@integrated_runtime.monolith_url, {
      method:, path:, body:,
      headers: { "X-Auth-Email" => actor.user.email, "X-Auth-Token" => actor.user.token,
                 "Accept" => "application/json" }.merge(headers)
    })
  end

  def journey_json(reply)
    JSON.parse(reply.body)
  end

  # Calls one MCP tool as the actor and answers [inner status, inner data]:
  # the tool re-calls the CLI API and wraps its status and JSON.
  def journey_mcp(actor, action, arguments)
    reply = LiveHandoff.send_request(@integrated_runtime.monolith_url, {
      method: "POST", path: "/mcp",
      headers: MCP_HEADERS.merge("Authorization" => "Bearer #{actor.mcp_token}"),
      body: { "jsonrpc" => "2.0", "id" => SecureRandom.hex(4), "method" => "tools/call",
              "params" => { "name" => MCP_TOOLS.fetch(action), "arguments" => arguments } }
    })
    expect(reply.status).to eq(200), "#{actor.company.name}: MCP #{action} answered #{reply.status}"
    text = journey_json(reply).fetch("result").fetch("content").first.fetch("text")
    inner = JSON.parse(text)
    [inner.fetch("status"), inner["data"]]
  end

  # Creates an entry for the actor through one client and answers its id.
  def journey_create(actor, via:, note:, minutes:, work_date: Date.current)
    status, data = journey_write(actor, :create, via:, entry_id: nil, note:, minutes:, work_date:)
    expect(status).to eq(200), "#{actor.company.name}: #{via} create answered #{status}: #{data}"
    Integer(data.fetch("entry").fetch("id"))
  end

  def journey_edit(actor, entry_id, via:, note:, minutes:, work_date: Date.current)
    status, data = journey_write(actor, :update, via:, entry_id:, note:, minutes:, work_date:)
    expect(status).to eq(200), "#{actor.company.name}: #{via} edit of #{entry_id} answered #{status}: #{data}"
  end

  def journey_delete(actor, entry_id, via:)
    status, data = journey_write(actor, :delete, via:, entry_id:)
    expect(status).to eq(200), "#{actor.company.name}: #{via} delete of #{entry_id} answered #{status}: #{data}"
  end

  # The web route takes the project at the top level and the duration as
  # duration; the CLI route takes both inside timesheet_entry, the duration
  # as duration_minutes; MCP takes the CLI fields as tool arguments.
  def journey_write(actor, action, via:, entry_id:, note: nil, minutes: nil, work_date: nil)
    project_id = actor.project.id
    case via
    when :mcp
      arguments = { "id" => entry_id, "project_id" => project_id, "duration_minutes" => minutes,
                    "work_date" => work_date&.iso8601, "note" => note }.compact
      arguments = { "id" => entry_id } if action == :delete
      journey_mcp(actor, action, arguments)
    when :cli
      fields = { "project_id" => project_id, "duration_minutes" => minutes, "work_date" => work_date&.iso8601,
                 "note" => note, "bill_status" => (action == :create ? "unbilled" : nil) }.compact
      journey_reply(journey_request(actor, *journey_route(action, "/api/v1/cli/timesheet_entries", entry_id),
                                    body: action == :delete ? nil : { "timesheet_entry" => fields }))
    when :web
      fields = { "duration" => minutes, "work_date" => work_date&.iso8601, "note" => note,
                 "bill_status" => (action == :create ? "unbilled" : nil) }.compact
      journey_reply(journey_request(actor, *journey_route(action, "/api/v1/timesheet_entry", entry_id),
                                    body: action == :delete ? nil : { "project_id" => project_id, "timesheet_entry" => fields }))
    end
  end

  def journey_route(action, base, entry_id)
    { create: ["POST", base], update: ["PATCH", "#{base}/#{entry_id}"], delete: ["DELETE", "#{base}/#{entry_id}"] }
      .fetch(action)
  end

  def journey_reply(reply)
    [reply.status, JSON.parse(reply.body)]
  rescue JSON::ParserError
    [reply.status, reply.body]
  end

  # The actor's entries the web entry list shows for one day, by id.
  def journey_listed(actor, on: Date.current)
    reply = journey_request(actor, "GET", "/api/v1/timesheet_entry?from=#{on.iso8601}&to=#{on.iso8601}")
    expect(reply.status).to eq(200), "#{actor.company.name}: entry list answered #{reply.status}"
    journey_json(reply).fetch("entries").values.flatten.index_by { |entry| Integer(entry.fetch("id")) }
  end

  # The actor's entries the time report shows for one day, by id. The report
  # reads the monolith projection.
  def journey_reported(actor, on: Date.current)
    query = "date_range=custom&from=#{on.iso8601}&to=#{on.iso8601}&team_member=#{actor.user.id}"
    reply = journey_request(actor, "GET", "/api/v1/reports/time_entries?#{query}")
    expect(reply.status).to eq(200), "#{actor.company.name}: time report answered #{reply.status}"
    journey_json(reply).fetch("reports").flat_map { |group| group.fetch("entries") }
                       .index_by { |entry| Integer(entry.fetch("id")) }
  end

  # Polls the block until it answers truthy and answers that value; on
  # timeout fails with the description and the last value seen.
  def journey_wait(description, within: WAIT_SECONDS, detail: -> { })
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + within
    loop do
      value = yield
      return value if value
      if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        raise "#{description}: not reached within #{within} s; last seen #{detail.call}"
      end

      sleep POLL_SECONDS
    end
  end

  # Waits until the time report shows exactly the expected duration and note
  # for each of the entries, and nothing for the absent ones. On timeout the
  # error names what the report and the projection last held for them.
  def journey_wait_reported(actor, expected, absent: [])
    seen = nil
    journey_wait("#{actor.company.name}: report shows #{expected} and not #{absent}",
                 detail: -> { seen&.merge(relay: seen.fetch(:relay).call) }) do
      reported = journey_reported(actor)
      seen = { report: (expected.keys + absent).index_with { |id| reported[id]&.values_at("duration", "note") },
               projection: journey_projection(actor.company, expected.keys + absent),
               relay: -> { journey_relay_state(actor.company, expected.keys + absent) } }
      expected.all? do |id, values|
        reported[id] && Float(reported[id].fetch("duration")) == values.fetch(:minutes) &&
          reported[id].fetch("note") == values.fetch(:note)
      end && absent.none? { |id| reported.key?(id) }
    end
  end

  # What Timekeeping's relay holds for the entries, for a timeout message:
  # each outbox row's position, generation and whether it was sent, the
  # relay's session lock, its failed jobs and both owners' generations.
  def journey_relay_state(company, ids)
    TimekeepingLiveHandoff.with_timekeeping_database do |connection|
      ids_array = PG::TextEncoder::Array.new.encode(ids.map { |id| Integer(id) })
      { outbox: connection.exec_params(
          "SELECT id, outbox_position, generation, sent_at IS NOT NULL AS sent FROM outbox_snapshots " \
          "WHERE company_id = $1 AND id = ANY($2::bigint[]) ORDER BY outbox_position", [company.id, ids_array]
        ).values,
        unsent_total: connection.exec("SELECT count(*) FROM outbox_snapshots WHERE sent_at IS NULL").getvalue(0, 0),
        relay_lock_held: connection.exec(
          "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND objid = #{LiveHandoff::TIMEKEEPING_RELAY_LOCK_KEY} AND granted"
        ).getvalue(0, 0),
        failed_jobs: connection.exec("SELECT left(error, 300) FROM solid_queue_failed_executions ORDER BY id DESC LIMIT 2").values,
        recent_jobs: connection.exec("SELECT class_name, finished_at FROM solid_queue_jobs ORDER BY id DESC LIMIT 3").values,
        timekeeping_generation: connection.exec("SELECT * FROM admission LIMIT 1").to_a,
        monolith_ownership: TimekeepingOwnership.uncached { TimekeepingOwnership.current.slice(:owner, :generation, :handoff_step) } }
    end
  rescue StandardError => e
    { relay_state_unreadable: "#{e.class}: #{e.message[0, 200]}" }
  end

  def journey_projection(company, ids)
    journey_monolith_rows(JOURNEY_LEGACY_SQL, company, ids).to_h do |row|
      [Integer(row.fetch("id")), [Float(row.fetch("duration")), row.fetch("note"), row.fetch("locked")]]
    end
  end

  # Waits until Timekeeping's relay has sent every outbox snapshot written so
  # far, so a handoff out of Timekeeping starts as an operator would start it.
  def journey_wait_relay_drained
    journey_wait("Timekeeping outbox drained") do
      TimekeepingLiveHandoff.with_timekeeping_database do |connection|
        through = connection.exec("SELECT COALESCE(MAX(outbox_position), 0) FROM outbox_snapshots").getvalue(0, 0)
        TimekeepingLiveHandoff.unsent_outbox_positions(connection, through: Integer(through)).empty?
      end
    end
  end

  def journey_store
    owner, monolith_store = TimekeepingOwnership.uncached do
      TimekeepingOwnership.where(id: TimekeepingOwnership::SINGLETON_ID).pick(:owner, :monolith_store)
    end
    STORES.fetch([owner, monolith_store])
  end

  # Each entry's locked, bill_status, duration and note as the store that owns
  # the entries now holds them. Timekeeping and the prepared store treat an
  # entry as locked exactly when a reservation of its company holds it.
  def journey_owned(company, entry_ids)
    ids = entry_ids.map { |id| Integer(id) }
    rows = case journey_store
           when :legacy then journey_monolith_rows(JOURNEY_LEGACY_SQL, company, ids)
           when :prepared then journey_monolith_rows(JOURNEY_RESERVED_SQL, company, ids)
           when :timekeeping
             TimekeepingLiveHandoff.with_timekeeping_database do |connection|
               connection.exec_params(JOURNEY_RESERVED_SQL,
                                      [company.id, PG::TextEncoder::Array.new.encode(ids)]).to_a
             end
    end
    rows.to_h do |row|
      [Integer(row.fetch("id")), { locked: [true, "t"].include?(row.fetch("locked")), bill_status: journey_bill_status(row),
                                   minutes: Float(row.fetch("duration")), note: row.fetch("note") }]
    end
  end

  # timesheet_entries stores bill_status as its enum's integer; Timekeeping
  # and the prepared store store the name.
  def journey_bill_status(row)
    value = row.fetch("bill_status")
    value.is_a?(Integer) ? TimesheetEntry.bill_statuses.key(value) : value
  end

  def journey_locked_ids(company, entry_ids)
    journey_owned(company, entry_ids).select { |_id, row| row.fetch(:locked) }.keys.sort
  end

  JOURNEY_RESERVED_SQL = <<~SQL.squish
    SELECT entries.id, entries.bill_status, entries.duration, entries.note,
           EXISTS (SELECT 1 FROM reservations
                   WHERE reservations.company_id = entries.company_id AND reservations.entry_id = entries.id) AS locked
    FROM entries
    WHERE entries.company_id = $1 AND entries.id = ANY($2::bigint[]) AND entries.discarded_at IS NULL
  SQL
  JOURNEY_LEGACY_SQL = <<~SQL.squish
    SELECT id, bill_status, duration, note, locked FROM timesheet_entries
    WHERE company_id = $1 AND id = ANY($2::bigint[]) AND discarded_at IS NULL
  SQL

  def journey_monolith_rows(sql, company, ids)
    ActiveRecord::Base.uncached do
      ActiveRecord::Base.connection.select_all(sql, "timekeeping journey", [company.id, "{#{ids.join(',')}}"]).to_a
    end
  end

  # Invoices, through the web API as the owner.
  def journey_direct_line(entry_id, minutes)
    { "name" => "Direct #{entry_id}", "description" => "direct", "date" => Date.current.iso8601, "rate" => 100,
      "quantity" => minutes, "timesheet_entry_id" => entry_id }
  end

  def journey_grouped_line(entry_ids, minutes)
    { "name" => "Grouped #{entry_ids.join('-')}", "description" => "grouped", "date" => Date.current.iso8601,
      "rate" => 100, "quantity" => minutes, "linked_timesheet_entry_ids" => entry_ids }
  end

  def journey_removed_line(line)
    { "id" => line.fetch("id"), "name" => line.fetch("name"), "date" => Date.current.iso8601,
      "rate" => line.fetch("rate"), "quantity" => line.fetch("quantity"), "_destroy" => true }
  end

  def journey_invoice_fields(actor)
    { "client_id" => actor.project.client_id, "issue_date" => Date.current.iso8601,
      "due_date" => 30.days.from_now.to_date.iso8601, "currency" => actor.company.base_currency }
  end

  # Answers the reply; the caller asserts its status.
  def journey_post_draft(actor, lines)
    journey_request(actor, "POST", "/api/v1/invoices", body: {
      "invoice" => journey_invoice_fields(actor).merge("status" => "draft", "invoice_number" => "E2E-#{SecureRandom.hex(4)}",
                                                       "invoice_line_items_attributes" => lines)
    })
  end

  # Creates a draft and answers its JSON (camelCase keys).
  def journey_create_draft(actor, lines)
    reply = journey_post_draft(actor, lines)
    expect(reply.status).to eq(200), "#{actor.company.name}: draft create answered #{reply.status}: #{reply.body}"
    journey_json(reply)
  end

  # Saves the invoice with these line changes and answers the reply.
  def journey_save(actor, invoice, lines, fields = {})
    journey_request(actor, "PATCH", "/api/v1/invoices/#{invoice.fetch('id')}", body: {
      "invoice" => journey_invoice_fields(actor).merge("invoice_number" => invoice.fetch("invoiceNumber"),
                                                       "invoice_line_items_attributes" => lines).merge(fields)
    })
  end

  def journey_saved(actor, invoice, lines, fields = {})
    reply = journey_save(actor, invoice, lines, fields)
    expect(reply.status).to eq(200), "#{actor.company.name}: save of #{invoice.fetch('id')} answered #{reply.status}: #{reply.body}"
    journey_json(reply)
  end

  def journey_line_for(invoice, entry_id)
    invoice.fetch("invoiceLineItems").find { |line| line["timesheetEntryId"] == entry_id } ||
      raise("invoice #{invoice.fetch('id')} has no direct line for entry #{entry_id}")
  end

  def journey_send(actor, invoice)
    reply = journey_request(actor, "POST", "/api/v1/invoices/#{invoice.fetch('id')}/send_invoice", body: {
      "invoice_email" => { "subject" => "Invoice", "message" => "Journey", "recipients" => ["billing@client.example"] }
    })
    expect(reply.status).to eq(200), "#{actor.company.name}: send of #{invoice.fetch('id')} answered #{reply.status}: #{reply.body}"
  end

  def journey_discard(actor, invoice)
    reply = journey_request(actor, "DELETE", "/api/v1/invoices/#{invoice.fetch('id')}")
    expect(reply.status).to be_between(200, 299),
                            "#{actor.company.name}: discard of #{invoice.fetch('id')} answered #{reply.status}: #{reply.body}"
  end

  # The PDF the download route renders: a 200 whose body is a PDF document.
  def journey_expect_pdf(actor, invoice)
    reply = journey_request(actor, "GET", "/api/v1/invoices/#{invoice.fetch('id')}/download", headers: { "Accept" => "*/*" })
    expect(reply.status).to eq(200), "#{actor.company.name}: PDF of #{invoice.fetch('id')} answered #{reply.status}"
    expect(reply.body.byteslice(0, 5)).to eq("%PDF-")
  end

  def journey_money(company)
    TimekeepingLiveHandoff.money(company_id: company.id)
  end
end
