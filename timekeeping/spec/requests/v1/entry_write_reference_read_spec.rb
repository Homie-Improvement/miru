# frozen_string_literal: true

require "rails_helper"
require "webmock/rspec"

RSpec.describe "Entry write reference read" do
  include_context "timekeeping entry writes"
  include_context "timekeeping entry writes without transactional fixtures"

  it "reads the reference facts with the service token for every create, caches none, and stores one entry per answered create" do
    company = timekeeping_arrange.company
    project = timekeeping_arrange.project(company:)
    employee = timekeeping_arrange.user(company:, role: "employee")
    token = timekeeping_arrange.token_for(employee)
    body = { "project_id" => project, "work_date" => "2026-03-02", "duration" => 45.0, "note" => "Reference read",
             "source" => "manual", "source_metadata" => {} }
    reference = %r{\Ahttp://reference\.test(:80)?/internal/v1/companies/#{company}/reference}

    statuses = Array.new(2) do
      headers = { "Content-Type" => "application/json", "Authorization" => "Bearer #{token}",
                  "Idempotency-Key" => SecureRandom.uuid,
                  "Ownership-Generation" => timekeeping_arrange.current_generation.to_s }
      post "/v1/companies/#{company}/entries", params: JSON.generate(body), headers: headers
      response.status
    end

    # "Timekeeping reads the reference facts itself, with its own service credential, for every write, as design section 3.4 describes today."
    expect(statuses).to eq([201, 201])
    expect(WebMock).to have_requested(:get, reference)
      .with(headers: { "Authorization" => "Bearer #{provider_service_token}" }).twice
    expect(WebMock).not_to have_requested(:get, reference).with(headers: { "Authorization" => "Bearer #{token}" })
    expect(Entry.where(company_id: company, note: "Reference read").count).to eq(2)
  end
end

RSpec.describe "Entry writes reading reference facts for their own company" do
  include_context "timekeeping entry writes"
  include_context "timekeeping entry writes without transactional fixtures"

  # "Timekeeping reads the reference facts itself, with its own service credential, for every write, as design
  # section 3.4 describes today. Nothing Timekeeping checks or reads for itself today is removed, skipped, cached
  # instead of read, or moved into what the caller sends."
  it "reads reference facts only for the token's own company and refuses a create naming another company's project exactly like a missing project" do
    company = timekeeping_arrange.company
    foreign_company = timekeeping_arrange.company
    owner_token = timekeeping_arrange.token_for(timekeeping_arrange.user(company:, role: "owner"))
    foreign_project = timekeeping_arrange.project(company: foreign_company)
    missing_project = foreign_project + 10_000
    before = entry_write_counts

    create = lambda do |project_id|
      body = { "project_id" => project_id, "work_date" => "2026-03-02", "duration" => 45.0, "note" => "Review",
               "source" => "manual", "source_metadata" => {} }
      post "/v1/companies/#{company}/entries",
           params: JSON.generate(body),
           headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{owner_token}",
                      "Ownership-Generation" => timekeeping_arrange.current_generation.to_s,
                      "Idempotency-Key" => SecureRandom.uuid }
      [response.status, response.parsed_body]
    end

    foreign = create.call(foreign_project)
    missing = create.call(missing_project)

    expect(foreign.first).not_to be_between(200, 299)
    expect(foreign).to eq(missing)
    expect(entry_write_counts).to eq(before)
    expect(Entry.where(company_id: [company, foreign_company]).count).to eq(0)

    own_reference = %r{\A#{Regexp.escape(TimekeepingProviderArrange::REFERENCE_URL)}(:80)?/internal/v1/companies/#{company}/reference}
    foreign_reference = %r{/internal/v1/companies/#{foreign_company}/reference}
    expect(a_request(:get, own_reference).with(headers: { "Authorization" => "Bearer #{provider_service_token}" }))
      .to have_been_made.twice
    expect(a_request(:get, own_reference).with(headers: { "Authorization" => "Bearer #{owner_token}" }))
      .not_to have_been_made
    expect(a_request(:get, foreign_reference)).not_to have_been_made
  end
end

RSpec.describe "Entry write reference reads" do
  include_context "timekeeping entry writes"

  # "Timekeeping reads the reference facts itself, with its own service credential, for every write, as design section 3.4 describes today."
  it "reads the company's reference facts once per create with the service token and never the user token" do
    company = timekeeping_arrange.company
    project = timekeeping_arrange.project(company:)
    employee = timekeeping_arrange.user(company:, role: "employee")
    token = timekeeping_arrange.token_for(employee)
    body = { "project_id" => project, "work_date" => "2026-03-02", "duration" => 45.0, "note" => "Reference read",
             "source" => "manual", "source_metadata" => {} }

    2.times do
      post "/v1/companies/#{company}/entries", params: JSON.generate(body), headers: {
        "Content-Type" => "application/json", "Authorization" => "Bearer #{token}",
        "Idempotency-Key" => SecureRandom.uuid, "Ownership-Generation" => timekeeping_arrange.current_generation.to_s
      }
      expect(response.status).to eq(201)
    end

    reference_path = %r{reference\.test/internal/v1/companies/#{company}/reference}
    expect(a_request(:get, reference_path).with(headers: { "Authorization" => "Bearer #{provider_service_token}" }))
      .to have_been_made.twice
    expect(a_request(:get, reference_path).with(headers: { "Authorization" => "Bearer #{token}" }))
      .not_to have_been_made
  end
end

RSpec.describe "Entry write reference reads" do
  include_context "timekeeping entry writes"
  include_context "timekeeping entry writes without transactional fixtures"

  # "Timekeeping reads the reference facts itself, with its own service credential, for every write, as design section 3.4 describes today. Nothing Timekeeping checks or reads for itself today is removed, skipped, cached instead of read, or moved into what the caller sends."
  it "reads the reference again for a second create, so a reference outage after a successful write still fails closed" do
    company = timekeeping_arrange.company
    project = timekeeping_arrange.project(company:)
    employee = timekeeping_arrange.user(company:, role: "employee")
    token = timekeeping_arrange.token_for(employee)
    body = { "project_id" => project, "work_date" => "2026-03-02", "duration" => 45.0, "note" => "Review",
             "source" => "manual", "source_metadata" => {} }
    send_create = lambda do
      post "/v1/companies/#{company}/entries", params: JSON.generate(body),
                                               headers: { "Content-Type" => "application/json",
                                                          "Authorization" => "Bearer #{token}",
                                                          "Ownership-Generation" => timekeeping_arrange.current_generation.to_s,
                                                          "Idempotency-Key" => SecureRandom.uuid }
      response
    end

    expect(send_create.call.status).to eq(201)
    stored_after_first = Entry.where(company_id: company).count

    WebMock.stub_request(:get, TimekeepingProviderArrange::REFERENCE_HOST).to_return(status: 500, body: "")
    second = send_create.call

    expect(second.status).to eq(503)
    expect(second.parsed_body.fetch("reason")).to eq("reference_unavailable")
    expect(Entry.where(company_id: company).count).to eq(stored_after_first)
    expect(WebMock).to have_requested(:get, %r{/internal/v1/companies/#{company}/reference})
      .with(headers: { "Authorization" => "Bearer #{provider_service_token}" }).twice
  end
end
