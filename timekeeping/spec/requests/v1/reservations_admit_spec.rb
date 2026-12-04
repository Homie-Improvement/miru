# frozen_string_literal: true

require "rails_helper"
require "webmock/rspec"

RSpec.describe "Reservation admit route" do
  context "more tests 2" do
    include_context "timekeeping entry writes"

    it "admit refuses a caller without the reservations.prepare grant, another company's token, a user token and no token, and changes nothing" do
      company = timekeeping_arrange.company
      other_company = timekeeping_arrange.company
      employee = timekeeping_arrange.user(company:, role: "employee")
      project = timekeeping_arrange.project(company:)
      free_entry = timekeeping_arrange.entry(company:, user: employee, project:)
      timekeeping_arrange.invoice(company:, invoice_id: 601)
      snapshot = lambda do
        { reservations: Reservation.order(:entry_id, :invoice_id).pluck(:entry_id, :invoice_id, :state),
          counts: reservation_row_counts }
      end
      baseline = snapshot.call

      # admit and prepare share the reservations.prepare grant, so a credential lacking it must drop both routes.
      without_prepare_grant = reservation_routes - %w[prepare admit]
      credentials = {
        "no token" => [nil, 401, "unauthorized"],
        "user token" => [timekeeping_arrange.token_for(timekeeping_arrange.user(company:, role: "owner")), 403, "forbidden"],
        "no operations" => [timekeeping_arrange.service_identity(company:, name: "reporting", operations: []), 403, "forbidden"],
        "every grant but reservations.prepare" => [
          timekeeping_arrange.service_identity(company:, name: "invoice-boundary", operations: without_prepare_grant),
          403, "forbidden"
        ],
        "other company" => [
          timekeeping_arrange.service_identity(company: other_company, name: "invoice-boundary", operations: ["prepare"]),
          404, "not_found"
        ]
      }

      expect(reservation_routes).to include("admit")
      credentials.each do |label, (credential, status, reason)|
        answer = reservation_post("admit", company:, credential:,
                                           body: { "invoice_id" => 601, "entries" => [free_entry] })

        expect([label, answer.status, answer.parsed_body]).to eq([label, status, { "reason" => reason }])
        expect([label, snapshot.call]).to eq([label, baseline])
      end
    end
  end

  context "more tests 3" do
    include_context "timekeeping entry writes"

    it "admit allows a token granting only reservations.prepare, lists the entry under the path company, and reserves nothing" do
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
  end

  context "more tests 4" do
    include_context "timekeeping entry writes"

    it "admit answers another company's entry as a not_found conflict and changes nothing" do
      company = timekeeping_arrange.company
      other_company = timekeeping_arrange.company
      foreign_user = timekeeping_arrange.user(company: other_company, role: "employee")
      foreign_project = timekeeping_arrange.project(company: other_company)
      foreign_entry = timekeeping_arrange.entry(company: other_company, user: foreign_user, project: foreign_project)
      timekeeping_arrange.invoice(company:, invoice_id: 603)
      credential = timekeeping_arrange.service_identity(company:, name: "invoice-boundary", operations: ["prepare"])
      before_counts = reservation_row_counts

      answer = reservation_post("admit", company:, credential:,
                                         body: { "invoice_id" => 603, "entries" => [foreign_entry] })

      expect(answer.status).to eq(409)
      expect(answer.parsed_body).to eq("reason" => "conflict",
                                       "conflicts" => [{ "entry_id" => foreign_entry, "reason" => "not_found" }])
      expect(reservation_row_counts).to eq(before_counts)
      expect(Reservation.where(entry_id: foreign_entry)).to be_empty
    end
  end

  context "more tests 5" do
    include_context "timekeeping entry writes"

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
  end

  context "while fenced or naming a discarded entry" do
    include_context "timekeeping entry writes"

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
end
