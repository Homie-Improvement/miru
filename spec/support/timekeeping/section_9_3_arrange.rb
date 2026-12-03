# frozen_string_literal: true

# Arranges the section 9.3 cases on the live runtime: each seeded company, an
# employee on a billable project, fresh unbilled entries, a draft holding
# them, and the reads of reservations, intents and operations that follow a
# save. Shared by spec/integration/timekeeping/section_9_3_spec.rb and the
# independent restart proof (spec/integration/timekeeping/independent_restart_spec.rb).
# The entry helpers sign in through the request-spec helpers, so the including
# group must be type: :request.
module TimekeepingSection93Arrange
  def section_9_3_companies
    { "Fork & Leaf Salads" => fork_and_leaf, "Copper Kettle Bakery" => copper_kettle }
  end

  # Runs the block for each company. aggregate_failures collects only failed
  # expectations, so a poll that times out for one company is recorded as a
  # failed expectation here; otherwise its error would skip the next company.
  def section_9_3_each_company
    section_9_3_companies.each do |name, company|
      yield name, company
    rescue TimekeepingSection93Live::PollTimeout => timeout
      expect(timeout).to be_nil, "#{name}: #{timeout.message}"
    end
  end

  # The first employee of the company who is a member of one of its billable
  # projects, with that project. Seeded employees can create entries on it.
  def section_9_3_employee_and_project(company)
    billable_projects = company.projects.kept.where(billable: true)
    company.users.with_role(:employee, company).order(:id).each do |user|
      project = billable_projects.joins(:project_members).where(project_members: { user_id: user.id }).order(:id).first
      return [user, project] if project
    end
    raise ArgumentError, "#{company.name} has no employee on a billable project"
  end

  # Creates an unbilled entry dated today as the employee, through the
  # timesheet entry API, which forwards the write to Timekeeping after
  # cutover. Waits until the projection row exists, because invoice lines
  # reference timesheet_entries.
  def section_9_3_fresh_entry(company:, employee:, project:, note:)
    entry_id = section_9_3_create_entry(company:, employee:, project:, note:)

    section_9_3_poll_until("#{company.name}: projection row for entry #{entry_id}") do
      TimesheetEntry.uncached { TimesheetEntry.unscoped.exists?(id: entry_id) }
    end
    TimesheetEntry.unscoped.find(entry_id)
  end

  # Creates an unbilled entry dated today as the employee, through the
  # timesheet entry API, and answers its id without waiting for the
  # projection, so it also works while Timekeeping's relay is held.
  def section_9_3_create_entry(company:, employee:, project:, note:)
    sign_in employee
    send_request :post, api_v1_timesheet_entry_index_path, params: {
      project_id: project.id, user_id: employee.id,
      timesheet_entry: { duration: 60, work_date: Date.current.iso8601, note:, bill_status: :unbilled }
    }, headers: auth_headers(employee)
    expect(response).to be_successful, "#{company.name}: creating #{note.inspect} answered #{response.status}"
    json_response.fetch("entry").fetch("id")
  end

  def section_9_3_line(entry)
    { name: "Section 9.3 work", date: Date.current, rate: 100, quantity: 60, timesheet_entry_id: entry.id }
  end

  def section_9_3_draft_holding(company:, project:, entries:)
    create(:invoice, company:, client: project.client, invoice_line_items_attributes: entries.map { |entry| section_9_3_line(entry) })
  end

  def section_9_3_reservations(company, entries)
    section_9_3_timekeeping_reservations(company_id: company.id, entry_ids: entries.map(&:id))
  end

  def section_9_3_latest_intent(company, invoice)
    InvoiceOperationIntent.uncached do
      InvoiceOperationIntent.where(company_id: company.id, invoice_id: invoice.id).order(:created_at).last
    end
  end

  # The Timekeeping state of one invoice operation, or nil when Timekeeping
  # never stored it.
  def section_9_3_operation_state(company, invoice, operation_id)
    section_9_3_timekeeping_operations(company_id: company.id, invoice_id: invoice.id)
      .find { |operation| operation.fetch(:operation_id) == operation_id.to_s }&.fetch(:state)
  end

  # Waits until Timekeeping stores the failed save's operation as aborted and
  # answers that state; the poll raises when the deadline passes first.
  def section_9_3_await_abort(name, company, invoice, intent)
    section_9_3_poll_until("#{name}: abort of operation #{intent.operation_id}",
                           satisfied: ->(observed) { observed == "aborted" }) do
      section_9_3_operation_state(company, invoice, intent.operation_id)
    end
  end

  # The adapter, with the given block called on every prepare outcome before
  # the save sees it. The block runs inside the invoice transaction, which
  # holds the invoice-identity lock by then.
  def section_9_3_after_prepare(adapter, &on_outcome)
    SimpleDelegator.new(adapter).tap do |wrapped|
      wrapped.define_singleton_method(:prepare) do |request|
        __getobj__.prepare(request).tap(&on_outcome)
      end
    end
  end

  def section_9_3_restore_adapters!
    allow(Invoices::ReservationAdapters).to receive(:for).and_call_original
  end

  def section_9_3_recover_now
    RecoverInvoiceOperationIntentsJob.perform_now(pickup_age: 0.seconds)
  end
end

RSpec.configure do |config|
  config.include TimekeepingSection93Arrange, integrated_runtime: true
end
