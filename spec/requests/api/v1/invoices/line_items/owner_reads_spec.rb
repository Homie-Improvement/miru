# frozen_string_literal: true

require "rails_helper"

# Candidate selection with the entry owner as its source. The fake Timekeeping
# is the owner and its relay is never asked to deliver, so no timesheet_entries
# row exists for an owner entry: the relay is paused.
RSpec.describe "Api::V1::Invoices::LineItems#index owner reads", type: :request do
  include_context "timekeeping contract fakes"

  let(:company) { create(:company) }
  let(:user) { create(:user, current_workspace_id: company.id) }
  let(:client) { create(:client, company:) }
  let(:project) { create(:project, billable: true, client:) }
  let(:work_date) { Date.current.iso8601 }

  before do
    create(:employment, company:, user:)
    user.add_role :admin, company
    create(:project_member, user:, project:)
    allow(Timekeeping::EntryApiClient).to receive(:new)
      .and_return(TimekeepingContract::FakeEntryApiClient.new(timekeeping: fake_timekeeping))
    sign_in user
  end

  def owner_reads_timekeeping_owns!
    TimekeepingOwnership.current.update!(owner: "timekeeping", generation: 2, handoff_step: nil)
  end

  # An entry only the fake owner holds. Its id is drawn from the
  # timesheet_entries sequence, so no local row can share it and a read that
  # showed a local row in its place cannot pass by matching ids.
  def owner_reads_entry(note, company_id: company.id, user_id: user.id, project_id: project.id)
    id = ActiveRecord::Base.connection.select_value("SELECT nextval(pg_get_serial_sequence('timesheet_entries', 'id'))")
    fake_timekeeping.add_entry(company_id:, user_id:, project_id:, work_date:, duration: 60.0, note:,
                               bill_status: "unbilled", id:).fetch("id")
  end

  def owner_reads_request(client_id: client.id)
    send_request :get, api_v1_line_items_invoices_path(client_id:), headers: auth_headers(user)
  end

  def owner_reads_offered_ids
    owner_reads_request
    expect(response).to have_http_status(:ok)
    json_response.fetch("new_line_item_entries").pluck("timesheet_entry_id")
  end

  # "Candidate selection reads Timekeeping (the owner), per design line 359 and rule L8 (section 6, line 553),
  # not the lagging projection." A failed owner read must not fall back to the projection, nor answer 200 with
  # an empty list.
  it "answers 503 and no projection candidates when Timekeeping owns entries and cannot be read" do
    projected = create(:timesheet_entry, user:, project:, bill_status: "unbilled", note: "Projection only candidate")
    owner_reads_timekeeping_owns!
    # The group stubs EntryApiClient.new with the fake client, so the real
    # constructor is restored before building the client that has no base URL.
    allow(Timekeeping::EntryApiClient).to receive(:new).and_call_original
    unreachable_client = Timekeeping::EntryApiClient.new(base_url: nil)
    allow(Timekeeping::EntryApiClient).to receive(:new).and_return(unreachable_client)

    owner_reads_request

    expect(response).to have_http_status(:service_unavailable)
    expect(json_response).to eq("errors" => "TIMEKEEPING_BASE_URL is not set")
    expect(response.body).not_to include(projected.note)
    expect(response.body).not_to include("timesheet-entry-#{projected.id}")
  end

  # "With the relay paused, a newly created entry is offered by `GET /api/v1/invoices/line_items` for its client,
  # and can be invoiced at once through the same path a user takes (candidate selection, then save)."
  it "offers an entry that only Timekeeping holds exactly once and never a projection-only row while the relay is paused" do
    projection_only = create(:timesheet_entry, user:, project:, work_date:, note: "projection only", bill_status: "unbilled")
    projection_only.update_columns(company_id: company.id)
    owner_reads_timekeeping_owns!
    entry_id = owner_reads_entry("Logged while the relay is paused")

    offered_ids = owner_reads_offered_ids

    expect(offered_ids.count(entry_id)).to eq(1)
    expect(offered_ids).not_to include(projection_only.id)
    expect(json_response.fetch("total_new_line_items")).to eq(1)
    offered = json_response.fetch("new_line_item_entries").find { |item| item["timesheet_entry_id"] == entry_id }
    expect(offered).to include("description" => "Logged while the relay is paused", "project_id" => project.id,
                               "user_id" => user.id)
    expect(TimesheetEntry.unscoped.where(id: entry_id)).not_to exist
  end

  # "After the relay resumes, the entry list and the projection catch up, and the invoiced entry shows as locked;
  # no duplicate candidates."
  it "offers an undelivered owner entry once and hides an undelivered owner entry already on a kept invoice, on every repeated request" do
    owner_reads_timekeeping_owns!
    free_entry_id = owner_reads_entry("Free work")
    invoiced_entry_id = owner_reads_entry("Already on a draft")
    draft = create(:invoice, company:, client:)
    # The save path already accepted this entry while unprojected; the row is
    # inserted directly to stand for that saved line item.
    InvoiceLineItem.insert_all!([{ invoice_id: draft.id, name: "Draft line", date: Date.current, rate: 100,
                                   quantity: 60, timesheet_entry_id: invoiced_entry_id,
                                   created_at: Time.current, updated_at: Time.current }])

    first = owner_reads_offered_ids
    expect(first).to eq([free_entry_id])

    # Repeating the read offers the same candidates and writes nothing.
    expect { expect(owner_reads_offered_ids).to eq(first) }
      .not_to change { [InvoiceLineItem.count, TimesheetEntry.unscoped.count] }
    expect(TimesheetEntry.unscoped.where(id: [free_entry_id, invoiced_entry_id])).not_to exist
  end

  it "hides an undelivered owner entry linked to a kept invoice's project line but offers it when only a discarded invoice holds it" do
    owner_reads_timekeeping_owns!
    linked_entry_id = owner_reads_entry("Linked on a kept draft")
    released_entry_id = owner_reads_entry("Linked on a discarded draft")
    link_to_project_line = lambda do |invoice, entry_id|
      line = create(:invoice_line_item, invoice:, timesheet_entry: nil)
      InvoiceLineItemTimeEntry.insert_all!([{ invoice_line_item_id: line.id, timesheet_entry_id: entry_id,
                                              created_at: Time.current, updated_at: Time.current }])
    end
    link_to_project_line.call(create(:invoice, company:, client:), linked_entry_id)
    discarded = create(:invoice, company:, client:)
    link_to_project_line.call(discarded, released_entry_id)
    # Discarding through the model asks the reservation service to release the
    # entry, which these specs do not run, so the invoice is marked discarded
    # without callbacks to stand for one discarded earlier.
    discarded.update_column(:discarded_at, Time.current)

    offered = owner_reads_offered_ids

    # "no duplicate candidates": an entry already on a kept invoice is never offered again.
    expect(offered).not_to include(linked_entry_id)
    expect(offered).to eq([released_entry_id])
  end

  it "offers only the current company's owner entries for its client while Timekeeping owns entries and the relay is paused" do
    other_client_project = create(:project, billable: true, client: create(:client, company:))
    create(:project_member, user:, project: other_client_project)
    other_company = create(:company)
    other_user = create(:user, current_workspace_id: other_company.id)
    create(:employment, company: other_company, user: other_user)
    other_project = create(:project, billable: true, client: create(:client, company: other_company))
    owner_reads_timekeeping_owns!

    own_entry_id = owner_reads_entry("Own company work")
    other_client_entry_id = owner_reads_entry("Another client's work", project_id: other_client_project.id)
    other_company_entry_id = owner_reads_entry(
      "Other company private work", company_id: other_company.id, user_id: other_user.id, project_id: other_project.id
    )
    # A row the owner holds for this company but naming another company's project must not be trusted.
    foreign_project_entry_id = owner_reads_entry("Foreign project work", project_id: other_project.id)
    entry_ids = [own_entry_id, other_client_entry_id, other_company_entry_id, foreign_project_entry_id]

    offered_ids = owner_reads_offered_ids

    expect(offered_ids).to eq([own_entry_id])
    expect(offered_ids).not_to include(other_client_entry_id, other_company_entry_id, foreign_project_entry_id)
    expect(response.body).not_to include("Other company private work")
    expect(response.body).not_to include("Foreign project work")
    team_member_ids = json_response.fetch("filter_options").fetch("team_members").pluck("value")
    expect(team_member_ids).not_to include(other_user.id)
    expect(TimesheetEntry.unscoped.where(id: entry_ids)).not_to exist
  end

  it "offers an entry the prepared local store holds while timesheet_entries has no row for it" do
    TimekeepingOwnership.current.update!(owner: "monolith", generation: 3, monolith_store: "prepared", handoff_step: nil)
    entry_id = ActiveRecord::Base.connection.select_value(ActiveRecord::Base.sanitize_sql_array([
      "INSERT INTO entries (company_id, user_id, project_id, work_date, duration, note, bill_status, created_at, updated_at) " \
      "VALUES (?, ?, ?, ?, 60.0, 'Prepared store work', 'unbilled', NOW(), NOW()) RETURNING id",
      company.id, user.id, project.id, Date.current
    ]))

    owner_reads_request

    expect(response).to have_http_status(:ok)
    offered = json_response.fetch("new_line_item_entries")
    expect(offered.pluck("timesheet_entry_id")).to eq([entry_id])
    expect(offered.first).to include("description" => "Prepared store work", "project_id" => project.id)
    expect(TimesheetEntry.unscoped.where(id: entry_id)).not_to exist
  end

  it "answers 404 for another company's client before reading the owner" do
    owner_reads_timekeeping_owns!
    other_company = create(:company)
    other_user = create(:user, current_workspace_id: other_company.id)
    other_project = create(:project, billable: true, client: create(:client, company: other_company))
    owner_reads_entry(
      "Other company private work", company_id: other_company.id, user_id: other_user.id, project_id: other_project.id
    )

    owner_reads_request(client_id: other_project.client_id)

    expect(response).to have_http_status(:not_found)
    expect(json_response["error"]).to eq("Client not found")
    expect(response.body).not_to include("Other company private work")
  end
end
