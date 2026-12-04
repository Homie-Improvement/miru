# frozen_string_literal: true

require "rails_helper"
require "webmock/rspec"

# The service-only admit cases. Access, the prepare-only grant and the
# not_found answer for another company's entry are covered for every provider
# by spec/contracts/timekeeping/reservations_examples.rb and by the route
# access matrix in reservations_auth_3_spec.rb.
RSpec.describe "Reservation admit route" do
  include_context "timekeeping entry writes"

  it "admit allows a token granting only reservations.prepare, and leaves the entry's version and locked flag as they were" do
    company = timekeeping_arrange.company
    employee = timekeeping_arrange.user(company:, role: "employee")
    project = timekeeping_arrange.project(company:)
    free_entry = timekeeping_arrange.entry(company:, user: employee, project:)
    timekeeping_arrange.invoice(company:, invoice_id: 602)
    prepare_only = timekeeping_arrange.service_identity(company:, name: "invoice-boundary", operations: ["prepare"])
    before_counts = reservation_row_counts
    version_before = Entry.find(free_entry).version

    answer = reservation_post("admit", company:, credential: prepare_only,
                                       body: { "invoice_id" => 602, "entries" => [free_entry] })

    expect(answer.status).to eq(200)
    expect(answer.parsed_body.fetch("entries")).to eq([{ "entry_id" => free_entry, "company_id" => company }])
    expect(reservation_row_counts).to eq(before_counts)
    expect(Reservation.where(entry_id: free_entry)).to be_empty
    expect(Entry.find(free_entry).version).to eq(version_before)
    expect(timekeeping_arrange.entry_locked(free_entry)).to be(false)
  end

  it "admit naming an invoice another company owns answers not_found and changes nothing" do
    company = timekeeping_arrange.company
    other_company = timekeeping_arrange.company
    employee = timekeeping_arrange.user(company:, role: "employee")
    project = timekeeping_arrange.project(company:)
    free_entry = timekeeping_arrange.entry(company:, user: employee, project:)
    timekeeping_arrange.invoice(company: other_company, invoice_id: 604)
    credential = timekeeping_arrange.service_identity(company:, name: "invoice-boundary", operations: ["prepare"])
    before_counts = reservation_row_counts

    answer = reservation_post("admit", company:, credential:,
                                       body: { "invoice_id" => 604, "entries" => [free_entry] })

    expect([answer.status, answer.parsed_body]).to eq([404, { "reason" => "not_found" }])
    expect(reservation_row_counts).to eq(before_counts)
  end

  # A new sent invoice admits its entries inside its own save, before its row
  # commits, so the monolith's reference endpoint holds no record of the id yet.
  it "admit naming an invoice id no company holds yet admits the entry, where prepare answers not_found" do
    company = timekeeping_arrange.company
    employee = timekeeping_arrange.user(company:, role: "employee")
    project = timekeeping_arrange.project(company:)
    free_entry = timekeeping_arrange.entry(company:, user: employee, project:)
    credential = timekeeping_arrange.service_identity(company:, name: "invoice-boundary", operations: ["prepare"])
    before_counts = reservation_row_counts

    admitted = reservation_post("admit", company:, credential:,
                                         body: { "invoice_id" => 607, "entries" => [free_entry] })
    prepared = reservation_post("prepare", company:, credential:,
                                           body: { "invoice_id" => 607, "operation_id" => SecureRandom.uuid,
                                                   "disposition" => "active", "entries" => [free_entry] })

    expect(admitted.status).to eq(200)
    expect(admitted.parsed_body).to eq("entries" => [{ "entry_id" => free_entry, "company_id" => company }])
    expect([prepared.status, prepared.parsed_body]).to eq([404, { "reason" => "not_found" }])
    expect(reservation_row_counts).to eq(before_counts)
  end

  it "admit is refused as stale_generation while Timekeeping is fenced, even at the last admitted generation" do
    company = timekeeping_arrange.company
    employee = timekeeping_arrange.user(company:, role: "employee")
    project = timekeeping_arrange.project(company:)
    free_entry = timekeeping_arrange.entry(company:, user: employee, project:)
    timekeeping_arrange.invoice(company:, invoice_id: 605)
    credential = timekeeping_arrange.service_identity(company:, name: "invoice-boundary", operations: ["prepare"])
    generation = timekeeping_arrange.current_generation
    Timekeeping::Admission.fence!
    before_counts = reservation_row_counts

    answer = reservation_post("admit", company:, credential:,
                                       body: { "invoice_id" => 605, "generation" => generation, "entries" => [free_entry] })

    expect([answer.status, answer.parsed_body]).to eq([409, { "reason" => "stale_generation" }])
    expect(reservation_row_counts).to eq(before_counts)
  end

  it "admit answers a discarded entry of the path company as a not_found conflict and changes nothing" do
    company = timekeeping_arrange.company
    employee = timekeeping_arrange.user(company:, role: "employee")
    project = timekeeping_arrange.project(company:)
    discarded_entry = timekeeping_arrange.entry(company:, user: employee, project:)
    Entry.where(id: discarded_entry).update_all(discarded_at: Time.current)
    timekeeping_arrange.invoice(company:, invoice_id: 606)
    credential = timekeeping_arrange.service_identity(company:, name: "invoice-boundary", operations: ["prepare"])
    before_counts = reservation_row_counts

    answer = reservation_post("admit", company:, credential:,
                                       body: { "invoice_id" => 606, "entries" => [discarded_entry] })

    expect(answer.status).to eq(409)
    expect(answer.parsed_body).to eq("reason" => "conflict",
                                     "conflicts" => [{ "entry_id" => discarded_entry, "reason" => "not_found" }])
    expect(reservation_row_counts).to eq(before_counts)
  end
end
