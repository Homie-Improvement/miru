# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Invoices::LineItems#index owner reads", type: :request do
  it "answers 503 and no projection candidates when Timekeeping owns entries and cannot be read" do
    company = create(:company)
    user = create(:user, current_workspace_id: company.id)
    client = create(:client, company:)
    project = create(:project, billable: true, client:)
    create(:employment, company:, user:)
    user.add_role :admin, company
    create(:project_member, user:, project:)
    projected = create(:timesheet_entry, user:, project:, bill_status: "unbilled", note: "Projection only candidate")
    TimekeepingOwnership.current.update!(owner: "timekeeping", generation: 2, handoff_step: nil)
    unreachable_client = Timekeeping::EntryApiClient.new(base_url: nil)
    allow(Timekeeping::EntryApiClient).to receive(:new).and_return(unreachable_client)
    sign_in user

    send_request :get, api_v1_line_items_invoices_path(client_id: client.id), headers: auth_headers(user)

    expect(response).to have_http_status(503)
    expect(json_response).to eq("errors" => "TIMEKEEPING_BASE_URL is not set")
    expect(response.body).not_to include(projected.note)
    expect(response.body).not_to include("timesheet-entry-#{projected.id}")
  end
end

RSpec.describe "Invoice candidates read from the entry owner while the relay is paused", type: :request do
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

  # The fake is the owner and fake_relay is never asked to deliver, so no
  # timesheet_entries row exists for these entries: the relay is paused.
  def paused_relay_owner_entry(note)
    id = ActiveRecord::Base.connection.select_value("SELECT nextval(pg_get_serial_sequence('timesheet_entries', 'id'))")
    fake_timekeeping.add_entry(company_id: company.id, user_id: user.id, project_id: project.id,
                               work_date:, duration: 60.0, note:, id:).fetch("id")
  end

  def paused_relay_offered_ids
    send_request :get, api_v1_line_items_invoices_path(client_id: client.id), headers: auth_headers(user)
    expect(response).to have_http_status(:ok)
    json_response.fetch("new_line_item_entries").pluck("timesheet_entry_id")
  end

  it "offers an undelivered owner entry once and hides an undelivered owner entry already on a kept invoice, on every repeated request" do
    TimekeepingOwnership.current.update!(owner: "timekeeping", generation: 2, handoff_step: nil)
    free_entry_id = paused_relay_owner_entry("Free work")
    invoiced_entry_id = paused_relay_owner_entry("Already on a draft")
    draft = create(:invoice, company:, client:)
    # The save path already accepted this entry while unprojected; the row is
    # inserted directly to stand for that saved line item.
    InvoiceLineItem.insert_all!([{ invoice_id: draft.id, name: "Draft line", date: Date.current, rate: 100,
                                   quantity: 60, timesheet_entry_id: invoiced_entry_id,
                                   created_at: Time.current, updated_at: Time.current }])

    # "After the relay resumes, the entry list and the projection catch up, and the invoiced entry shows as locked; no duplicate candidates."
    first = paused_relay_offered_ids
    expect(first).to eq([free_entry_id])

    # Repeating the read offers the same candidates and writes nothing.
    expect { expect(paused_relay_offered_ids).to eq(first) }
      .not_to change { [InvoiceLineItem.count, TimesheetEntry.unscoped.count] }
    expect(TimesheetEntry.unscoped.where(id: [free_entry_id, invoiced_entry_id])).not_to exist
  end
end

RSpec.describe "Invoice candidates exclude linked owner entries while the relay is paused", type: :request do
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

  def linked_owner_entry(note)
    id = ActiveRecord::Base.connection.select_value("SELECT nextval(pg_get_serial_sequence('timesheet_entries', 'id'))")
    fake_timekeeping.add_entry(company_id: company.id, user_id: user.id, project_id: project.id,
                               work_date:, duration: 30.0, note:, id:).fetch("id")
  end

  def linked_owner_aggregate_line(invoice, entry_id)
    line = create(:invoice_line_item, invoice:, timesheet_entry: nil)
    InvoiceLineItemTimeEntry.insert_all!([{ invoice_line_item_id: line.id, timesheet_entry_id: entry_id,
                                            created_at: Time.current, updated_at: Time.current }])
  end

  it "hides an undelivered owner entry linked to a kept invoice's project line but offers it when only a discarded invoice holds it" do
    TimekeepingOwnership.current.update!(owner: "timekeeping", generation: 2, handoff_step: nil)
    linked_entry_id = linked_owner_entry("Linked on a kept draft")
    released_entry_id = linked_owner_entry("Linked on a discarded draft")
    linked_owner_aggregate_line(create(:invoice, company:, client:), linked_entry_id)
    discarded = create(:invoice, company:, client:)
    linked_owner_aggregate_line(discarded, released_entry_id)
    # Discarding through the model asks the reservation service to release the
    # entry, which these specs do not run, so the invoice is marked discarded
    # without callbacks to stand for one discarded earlier.
    discarded.update_column(:discarded_at, Time.current)

    send_request :get, api_v1_line_items_invoices_path(client_id: client.id), headers: auth_headers(user)

    expect(response).to have_http_status(:ok)
    offered = json_response.fetch("new_line_item_entries").pluck("timesheet_entry_id")
    # "no duplicate candidates": an entry already on a kept invoice is never offered again.
    expect(offered).not_to include(linked_entry_id)
    expect(offered).to eq([released_entry_id])
  end
end

RSpec.describe "Api::V1::Invoices::LineItems#index when Timekeeping owns entries", type: :request do
  include_context "timekeeping contract fakes"

  it "offers only the current company's owner entries for its client while Timekeeping owns entries and the relay is paused" do
    company = create(:company)
    other_company = create(:company)
    user = create(:user, current_workspace_id: company.id)
    create(:employment, company:, user:)
    user.add_role :admin, company
    client = create(:client, company:)
    project = create(:project, billable: true, client:)
    create(:project_member, user:, project:)

    other_user = create(:user, current_workspace_id: other_company.id)
    create(:employment, company: other_company, user: other_user)
    other_project = create(:project, billable: true, client: create(:client, company: other_company))

    allow(Timekeeping::EntryApiClient).to receive(:new)
      .and_return(TimekeepingContract::FakeEntryApiClient.new(timekeeping: fake_timekeeping))
    TimekeepingOwnership.current.update!(owner: "timekeeping", generation: 2, handoff_step: nil)
    next_entry_id = lambda do
      ActiveRecord::Base.connection.select_value("SELECT nextval(pg_get_serial_sequence('timesheet_entries', 'id'))")
    end
    work_date = Date.current.iso8601

    # The relay never delivers, so timesheet_entries has no row for any of these entries.
    own_entry_id = fake_timekeeping.add_entry(
      company_id: company.id, user_id: user.id, project_id: project.id, work_date:, duration: 60.0,
      note: "Own company work", bill_status: "unbilled", id: next_entry_id.call
    ).fetch("id")
    other_company_entry_id = fake_timekeeping.add_entry(
      company_id: other_company.id, user_id: other_user.id, project_id: other_project.id, work_date:,
      duration: 60.0, note: "Other company private work", bill_status: "unbilled", id: next_entry_id.call
    ).fetch("id")
    # A row the owner holds for this company but naming another company's project must not be trusted.
    foreign_project_entry_id = fake_timekeeping.add_entry(
      company_id: company.id, user_id: user.id, project_id: other_project.id, work_date:, duration: 60.0,
      note: "Foreign project work", bill_status: "unbilled", id: next_entry_id.call
    ).fetch("id")

    sign_in user
    send_request :get, api_v1_line_items_invoices_path(client_id: client.id), headers: auth_headers(user)

    expect(response).to have_http_status(:ok)
    offered_ids = json_response.fetch("new_line_item_entries").pluck("timesheet_entry_id")
    # "With the relay paused, a newly created entry is offered by `GET /api/v1/invoices/line_items` for its client"
    expect(offered_ids).to eq([own_entry_id])
    expect(offered_ids).not_to include(other_company_entry_id, foreign_project_entry_id)
    expect(response.body).not_to include("Other company private work")
    expect(response.body).not_to include("Foreign project work")
    team_member_ids = json_response.fetch("filter_options").fetch("team_members").pluck("value")
    expect(team_member_ids).not_to include(other_user.id)
    expect(TimesheetEntry.unscoped.where(id: [own_entry_id, other_company_entry_id, foreign_project_entry_id])).not_to exist
  end
end

RSpec.describe "Invoice candidate selection reads the entry owner", type: :request do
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

  it "offers an entry that only Timekeeping holds exactly once and never a projection-only row while the relay is paused" do
    projection_only = create(:timesheet_entry, user:, project:, work_date:, note: "projection only", bill_status: "unbilled")
    projection_only.update_columns(company_id: company.id)
    TimekeepingOwnership.current.update!(owner: "timekeeping", generation: 2, handoff_step: nil)
    entry_id = ActiveRecord::Base.connection.select_value(
      "SELECT nextval(pg_get_serial_sequence('timesheet_entries', 'id'))"
    ).to_i
    # The relay never delivers, so timesheet_entries has no row for this entry.
    fake_timekeeping.add_entry(company_id: company.id, user_id: user.id, project_id: project.id,
                               work_date:, duration: 45.0, note: "Logged while the relay is paused",
                               bill_status: "unbilled", id: entry_id)

    # "With the relay paused, a newly created entry is offered by `GET /api/v1/invoices/line_items` for its client,
    # and can be invoiced at once through the same path a user takes (candidate selection, then save)."
    send_request :get, api_v1_line_items_invoices_path(client_id: client.id), headers: auth_headers(user)

    expect(response).to have_http_status(:ok)
    offered_ids = json_response.fetch("new_line_item_entries").pluck("timesheet_entry_id")
    expect(offered_ids.count(entry_id)).to eq(1)
    expect(offered_ids).not_to include(projection_only.id)
    expect(json_response.fetch("total_new_line_items")).to eq(1)
    offered = json_response.fetch("new_line_item_entries").find { |item| item["timesheet_entry_id"] == entry_id }
    expect(offered).to include("description" => "Logged while the relay is paused", "project_id" => project.id,
                               "user_id" => user.id)
    expect(TimesheetEntry.unscoped.where(id: entry_id)).not_to exist
  end
end

RSpec.describe "Invoice candidate selection excludes invoiced owner entries", type: :request do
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

  def invoiced_owner_entry_id(note)
    id = ActiveRecord::Base.connection.select_value(
      "SELECT nextval(pg_get_serial_sequence('timesheet_entries', 'id'))"
    ).to_i
    fake_timekeeping.add_entry(company_id: company.id, user_id: user.id, project_id: project.id,
                               work_date:, duration: 30.0, note:, bill_status: "unbilled", id:)
    id
  end

  it "hides an unprojected owner entry already on a kept invoice of this company and still offers a free one" do
    TimekeepingOwnership.current.update!(owner: "timekeeping", generation: 2, handoff_step: nil)
    invoiced_id = invoiced_owner_entry_id("Already on a draft")
    free_id = invoiced_owner_entry_id("Still free")
    invoice = create(:invoice, company:, client:)
    # Inserted without callbacks: the entry is not in timesheet_entries, as while the relay is paused.
    InvoiceLineItem.insert_all!([{ invoice_id: invoice.id, name: "Draft line", date: Date.current, rate: 100,
                                   quantity: 30, timesheet_entry_id: invoiced_id,
                                   created_at: Time.current, updated_at: Time.current }])

    # "After the relay resumes, the entry list and the projection catch up, and the invoiced entry shows as locked;
    # no duplicate candidates."
    send_request :get, api_v1_line_items_invoices_path(client_id: client.id), headers: auth_headers(user)

    expect(response).to have_http_status(:ok)
    offered_ids = json_response.fetch("new_line_item_entries").pluck("timesheet_entry_id")
    expect(offered_ids.count(invoiced_id)).to eq(0)
    expect(offered_ids).to eq([free_id])
  end
end

RSpec.describe "Invoice candidate selection when the owner cannot be read", type: :request do
  let(:company) { create(:company) }
  let(:user) { create(:user, current_workspace_id: company.id) }
  let(:client) { create(:client, company:) }
  let(:project) { create(:project, billable: true, client:) }

  before do
    create(:employment, company:, user:)
    user.add_role :admin, company
    create(:project_member, user:, project:)
    sign_in user
  end

  it "answers 503 and offers no projection rows when Timekeeping owns entries and cannot be read" do
    projected = create(:timesheet_entry, user:, project:, note: "stale projection row", bill_status: "unbilled")
    TimekeepingOwnership.current.update!(owner: "timekeeping", generation: 2, handoff_step: nil)
    missing_url_client = Timekeeping::EntryApiClient.new(base_url: nil)
    allow(Timekeeping::EntryApiClient).to receive(:new).and_return(missing_url_client)

    # "Candidate selection reads Timekeeping (the owner), per design line 359 and rule L8 (section 6, line 553),
    # not the lagging projection."
    send_request :get, api_v1_line_items_invoices_path(client_id: client.id), headers: auth_headers(user)

    expect(response).to have_http_status(:service_unavailable)
    expect(json_response).to eq("errors" => "TIMEKEEPING_BASE_URL is not set")
    expect(response.body).not_to include(projected.note)
  end
end

RSpec.describe "Api::V1::Invoices::LineItems owner reads: invoiced entry with the relay paused", type: :request do
  include_context "timekeeping contract fakes"

  it "does not offer again an owner-only entry already on a kept draft invoice while the relay is paused" do
    company = create(:company)
    admin = create(:user, current_workspace_id: company.id)
    create(:employment, company:, user: admin)
    admin.add_role :admin, company
    client = create(:client, company:)
    project = create(:project, billable: true, client:)
    create(:project_member, user: admin, project:)
    draft = create(:invoice, company:, client:)

    allow(Timekeeping::EntryApiClient).to receive(:new)
      .and_return(TimekeepingContract::FakeEntryApiClient.new(timekeeping: fake_timekeeping))
    TimekeepingOwnership.current.update!(owner: "timekeeping", generation: 2, handoff_step: nil)
    next_id = -> { ActiveRecord::Base.connection.select_value("SELECT nextval(pg_get_serial_sequence('timesheet_entries', 'id'))") }
    work_date = Date.current.iso8601
    invoiced_id = fake_timekeeping.add_entry(company_id: company.id, user_id: admin.id, project_id: project.id,
                                             work_date:, duration: 60.0, note: "Already on the draft", id: next_id.call,
                                             bill_status: "unbilled").fetch("id")
    free_id = fake_timekeeping.add_entry(company_id: company.id, user_id: admin.id, project_id: project.id,
                                         work_date:, duration: 30.0, note: "Not invoiced yet", id: next_id.call,
                                         bill_status: "unbilled").fetch("id")
    # The relay is paused: the line item names an entry that has no timesheet_entries row yet.
    InvoiceLineItem.insert_all!([{ invoice_id: draft.id, name: "Paused", date: Date.current, rate: 100,
                                   quantity: 60, timesheet_entry_id: invoiced_id,
                                   created_at: Time.current, updated_at: Time.current }])
    expect(TimesheetEntry.unscoped.where(id: [invoiced_id, free_id])).not_to exist

    sign_in admin
    send_request :get, api_v1_line_items_invoices_path(client_id: client.id), headers: auth_headers(admin)

    expect(response).to have_http_status(:ok)
    offered_ids = json_response.fetch("new_line_item_entries").pluck("timesheet_entry_id")
    # "After the relay resumes, the entry list and the projection catch up, and the invoiced entry shows as locked; no duplicate candidates."
    expect(offered_ids).not_to include(invoiced_id)
    # "With the relay paused, a newly created entry is offered by `GET /api/v1/invoices/line_items` for its client, and can be invoiced at once through the same path a user takes (candidate selection, then save)."
    expect(offered_ids).to eq([free_id])
  end
end

RSpec.describe "Api::V1::Invoices::LineItems owner reads: unreadable owner", type: :request do
  it "answers 503 and offers no projection candidate when Timekeeping owns entries and cannot be read" do
    company = create(:company)
    admin = create(:user, current_workspace_id: company.id)
    create(:employment, company:, user: admin)
    admin.add_role :admin, company
    client = create(:client, company:)
    project = create(:project, billable: true, client:)
    create(:project_member, user: admin, project:)
    projected = create(:timesheet_entry, user: admin, project:, bill_status: "unbilled", note: "Stale projection copy")

    TimekeepingOwnership.current.update!(owner: "timekeeping", generation: 2, handoff_step: nil)
    unreachable_client = Timekeeping::EntryApiClient.new(base_url: nil)
    allow(Timekeeping::EntryApiClient).to receive(:new).and_return(unreachable_client)

    sign_in admin
    send_request :get, api_v1_line_items_invoices_path(client_id: client.id), headers: auth_headers(admin)

    # "Candidate selection reads Timekeeping (the owner), per design line 359 and rule L8 (section 6, line 553), not the lagging projection."
    # A failed owner read must not fall back to the projection, nor answer 200 with an empty list.
    expect(response).to have_http_status(:service_unavailable)
    expect(response.body).not_to include("Stale projection copy")
    expect(response.body).not_to include("timesheet-entry-#{projected.id}")
  end
end

RSpec.describe "Api::V1::Invoices::LineItems owner reads: company and client scope", type: :request do
  include_context "timekeeping contract fakes"

  it "offers only this company's owner entry and never another company's entry or another client's entry" do
    company = create(:company)
    admin = create(:user, current_workspace_id: company.id)
    create(:employment, company:, user: admin)
    admin.add_role :admin, company
    client = create(:client, company:)
    project = create(:project, billable: true, client:)
    create(:project_member, user: admin, project:)
    other_client_project = create(:project, billable: true, client: create(:client, company:))
    create(:project_member, user: admin, project: other_client_project)

    other_company = create(:company)
    other_user = create(:user, current_workspace_id: other_company.id)
    create(:employment, company: other_company, user: other_user)
    other_company_project = create(:project, billable: true, client: create(:client, company: other_company))

    allow(Timekeeping::EntryApiClient).to receive(:new)
      .and_return(TimekeepingContract::FakeEntryApiClient.new(timekeeping: fake_timekeeping))
    TimekeepingOwnership.current.update!(owner: "timekeeping", generation: 2, handoff_step: nil)
    next_id = -> { ActiveRecord::Base.connection.select_value("SELECT nextval(pg_get_serial_sequence('timesheet_entries', 'id'))") }
    work_date = Date.current.iso8601
    own_id = fake_timekeeping.add_entry(company_id: company.id, user_id: admin.id, project_id: project.id,
                                        work_date:, duration: 60.0, note: "Own client work", id: next_id.call,
                                        bill_status: "unbilled").fetch("id")
    other_client_id = fake_timekeeping.add_entry(company_id: company.id, user_id: admin.id,
                                                 project_id: other_client_project.id, work_date:, duration: 60.0,
                                                 note: "Another client's work", id: next_id.call,
                                                 bill_status: "unbilled").fetch("id")
    foreign_id = fake_timekeeping.add_entry(company_id: other_company.id, user_id: other_user.id,
                                            project_id: other_company_project.id, work_date:, duration: 60.0,
                                            note: "Other company private work", id: next_id.call,
                                            bill_status: "unbilled").fetch("id")

    sign_in admin
    send_request :get, api_v1_line_items_invoices_path(client_id: client.id), headers: auth_headers(admin)

    expect(response).to have_http_status(:ok)
    offered_ids = json_response.fetch("new_line_item_entries").pluck("timesheet_entry_id")
    # "With the relay paused, a newly created entry is offered by `GET /api/v1/invoices/line_items` for its client, and can be invoiced at once through the same path a user takes (candidate selection, then save)."
    expect(offered_ids).to eq([own_id])
    expect(offered_ids).not_to include(other_client_id, foreign_id)
    expect(response.body).not_to include("Other company private work")
  end
end

RSpec.describe "Api::V1::Invoices::LineItems owner reads: prepared store and foreign client", type: :request do
  include_context "timekeeping contract fakes"

  let(:company) { create(:company) }
  let(:admin) { create(:user, current_workspace_id: company.id) }
  let(:client) { create(:client, company:) }
  let(:project) { create(:project, billable: true, client:) }

  before do
    create(:employment, company:, user: admin)
    admin.add_role :admin, company
    create(:project_member, user: admin, project:)
    allow(Timekeeping::EntryApiClient).to receive(:new)
      .and_return(TimekeepingContract::FakeEntryApiClient.new(timekeeping: fake_timekeeping))
    sign_in admin
  end

  it "offers an entry the prepared local store holds while timesheet_entries has no row for it" do
    TimekeepingOwnership.current.update!(owner: "monolith", generation: 3, monolith_store: "prepared", handoff_step: nil)
    entry_id = ActiveRecord::Base.connection.select_value(ActiveRecord::Base.sanitize_sql_array([
      "INSERT INTO entries (company_id, user_id, project_id, work_date, duration, note, bill_status, created_at, updated_at) " \
      "VALUES (?, ?, ?, ?, 60.0, 'Prepared store work', 'unbilled', NOW(), NOW()) RETURNING id",
      company.id, admin.id, project.id, Date.current
    ]))

    send_request :get, api_v1_line_items_invoices_path(client_id: client.id), headers: auth_headers(admin)

    expect(response).to have_http_status(:ok)
    offered = json_response.fetch("new_line_item_entries")
    expect(offered.pluck("timesheet_entry_id")).to eq([entry_id])
    expect(offered.first).to include("description" => "Prepared store work", "project_id" => project.id)
    expect(TimesheetEntry.unscoped.where(id: entry_id)).not_to exist
  end

  it "answers 404 for another company's client before reading the owner" do
    TimekeepingOwnership.current.update!(owner: "timekeeping", generation: 2, handoff_step: nil)
    other_company = create(:company)
    other_user = create(:user, current_workspace_id: other_company.id)
    other_project = create(:project, billable: true, client: create(:client, company: other_company))
    fake_timekeeping.add_entry(company_id: other_company.id, user_id: other_user.id, project_id: other_project.id,
                               work_date: Date.current.iso8601, duration: 60.0, note: "Other company private work",
                               bill_status: "unbilled")

    send_request :get, api_v1_line_items_invoices_path(client_id: other_project.client_id), headers: auth_headers(admin)

    expect(response).to have_http_status(:not_found)
    expect(json_response["error"]).to eq("Client not found")
    expect(response.body).not_to include("Other company private work")
  end
end
