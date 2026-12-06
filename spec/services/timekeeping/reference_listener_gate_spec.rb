# frozen_string_literal: true

require "rails_helper"
require "rack/mock"

RSpec.describe Timekeeping::ReferenceListenerGate do
  it "answers 404 not_found for user routes and other internal routes without reaching the app" do
    reached = []
    inner_app = lambda do |env|
      reached << env["PATH_INFO"]
      [200, { "content-type" => "application/json" }, ["{}"]]
    end
    gate = described_class.new(inner_app, routes: Rails.application.routes)
    request = Rack::MockRequest.new(gate)

    with_timekeeping_service_token do |token|
      headers = { "HTTP_AUTHORIZATION" => "Bearer #{token}", "HTTP_HOST" => "www.example.com" }
      responses = [
        request.get("/", headers),
        request.get("/api/v1/timesheet_entry", headers),
        request.post("/api/v1/timesheet_entry", headers.merge(input: "{}")),
        request.post("/internal/v1/timekeeping/entry-snapshots", headers.merge(input: "{}")),
        request.post("/internal/v1/companies/1/reference", headers),
        request.put("/internal/v1/companies/1/reference", headers),
        request.patch("/internal/v1/companies/1/reference", headers),
        request.delete("/internal/v1/companies/1/reference", headers),
        request.get("/api/v1/timesheet_entry?next=/internal/v1/companies/1/reference", headers),
        request.get("/internal/v1/companies/1/reference/extra", headers),
        request.get("/internal/v1/companies/1/reference/../../../../api/v1/timesheet_entry", headers)
      ]

      responses.each do |response|
        expect(response.status).to eq(404)
        expect(JSON.parse(response.body)).to eq("reason" => "not_found")
        expect(response.body).not_to include(token)
      end
    end
    expect(reached).to be_empty
  end

  it "keeps the service-token check on the reference read behind the gate" do
    company = create(:company)
    project = create(:project, client: create(:client, company:), billable: true)
    request = Rack::MockRequest.new(described_class.new(Rails.application, routes: Rails.application.routes))
    path = "/internal/v1/companies/#{company.id}/reference?project_ids=#{project.id}"
    host = { "HTTP_HOST" => "www.example.com" }

    # "The user token and its claims, the signing key setup, the service credential, and the fail-closed `503 reference_unavailable` stay as they are."
    with_timekeeping_service_token do |token|
      refused = [
        request.get(path, host),
        request.get(path, host.merge("HTTP_AUTHORIZATION" => "Bearer #{SecureRandom.hex(32)}")),
        request.get(path, host.merge("HTTP_AUTHORIZATION" => "Bearer user.token.value"))
      ]
      refused.each do |response|
        expect(response.status).to eq(401)
        expect(JSON.parse(response.body)).to eq("reason" => "unauthorized")
        expect(response.body).not_to include(project.id.to_s)
      end

      admitted = request.get(path, host.merge("HTTP_AUTHORIZATION" => "Bearer #{token}"))
      expect(admitted.status).to eq(200)
      expect(admitted.body).not_to include(token)
    end

    with_timekeeping_env(Internal::V1::BaseController::SERVICE_TOKEN_ENV, "") do
      response = request.get(path, host.merge("HTTP_AUTHORIZATION" => "Bearer "))
      expect(response.status).to eq(401)
    end
  end

  # The listener's rackup must put the gate in front of the app; without it the
  # listener would answer every user and internal route.
  it "is mounted by config/timekeeping_reference.ru in front of the app" do
    listener = Rack::Builder.parse_file(Rails.root.join("config/timekeeping_reference.ru").to_s)
    request = Rack::MockRequest.new(listener)
    host = { "HTTP_HOST" => "www.example.com" }

    user_route = request.get("/api/v1/timesheet_entry", host)
    expect(user_route.status).to eq(404)
    expect(JSON.parse(user_route.body)).to eq("reason" => "not_found")

    reference = request.get("/internal/v1/companies/#{create(:company).id}/reference", host)
    expect(reference.status).to eq(401)
    expect(JSON.parse(reference.body)).to eq("reason" => "unauthorized")
  end

  it "passes a GET of the company reference route on to the app it wraps" do
    seen_paths = []
    inner_app = lambda do |env|
      seen_paths << env["PATH_INFO"]
      [200, { "content-type" => "application/json" }, ['{"ok":true}']]
    end
    gate = described_class.new(inner_app, routes: Rails.application.routes)

    status, _headers, body = gate.call(Rack::MockRequest.env_for("/internal/v1/companies/7/reference", method: "GET"))

    expect(status).to eq(200)
    expect(body.each.to_a.join).to eq('{"ok":true}')
    expect(seen_paths).to eq(["/internal/v1/companies/7/reference"])
  end
end
