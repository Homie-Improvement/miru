# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::EntryCommand do
  # "A test proves Timekeeping still fetches the reference facts itself on an entry write: it fails if the facts come from the caller instead."
  it "carries the facts the reference client fetched, never facts the caller put in the body" do
    fetched = Timekeeping::ReferenceClient::Facts.new(
      company_id: 3, edit_days: 1, users: [Timekeeping::ReferenceClient::User.new(id: 7, role: "owner")],
      projects: [Timekeeping::ReferenceClient::Project.new(id: 11, company_id: 3, billable: false, member_user_ids: [])],
      missing_project_ids: [], agents: []
    )
    reference_client = instance_double(Timekeeping::ReferenceClient, fetch: fetched)
    identity = Timekeeping::Identity.new(kind: :user, status: :verified, user_id: 7, company_id: 3, role: "owner")
    # Facts that disagree with the fetched ones, so the test fails if the command takes facts from the caller.
    body = { "project_id" => 11, "work_date" => "2026-03-02", "duration" => 30.0, "edit_days" => 99, "billable" => true,
             "facts" => { "edit_days" => 99, "projects" => [{ "id" => 11, "company_id" => 3, "billable" => true }] } }

    command = described_class.build(
      route: :create, identity:, bearer: "caller-token", company_id: 3, entry_id: nil,
      headers: { "Idempotency-Key" => "reference-source-1", "Ownership-Generation" => "1" },
      raw_body: JSON.generate(body), reference_client:, today: Date.new(2026, 3, 3)
    )

    expect(command).to be_a(described_class)
    expect(command.facts).to equal(fetched)
    expect(command.facts.edit_days).to eq(1)
    expect(command.facts.projects.map(&:billable)).to eq([false])
    expect(reference_client).to have_received(:fetch).once.with(company_id: 3, project_ids: [11])
  end
end
