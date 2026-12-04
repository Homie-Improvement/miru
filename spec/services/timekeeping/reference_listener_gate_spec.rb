require "rails_helper"
require "rack/mock"

RSpec.describe Timekeeping::ReferenceListenerGate do
  context "more tests 2" do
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
        request.delete("/internal/v1/companies/1/reference", headers)
      ]

      responses.each do |response|
        expect(response.status).to eq(404)
        expect(JSON.parse(response.body)).to eq("reason" => "not_found")
        expect(response.body).not_to include(token)
      end
    end
    expect(reached).to be_empty
  end
  end

  context "more tests 3" do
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
  end

  context "more tests 4" do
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

  context "more tests 5" do
  it "answers 404 not_found for user routes, the snapshot route and a POST to the reference path without calling the app" do
    calls = 0
    inner_app = lambda do |_env|
      calls += 1
      [200, {}, ["inner"]]
    end
    gate = described_class.new(inner_app, routes: Rails.application.routes)
    refused = [
      ["GET", "/"],
      ["GET", "/api/v1/timesheet_entry"],
      ["POST", "/api/v1/timesheet_entry"],
      ["POST", "/internal/v1/timekeeping/entry-snapshots"],
      ["POST", "/internal/v1/companies/7/reference"],
      ["DELETE", "/internal/v1/companies/7/reference"]
    ]

    answers = refused.map do |method, path|
      status, _headers, body = gate.call(Rack::MockRequest.env_for(path, method:))
      [method, path, status, JSON.parse(body.each.to_a.join)]
    end

    expect(answers).to eq(refused.map { |method, path| [method, path, 404, { "reason" => "not_found" }] })
    expect(calls).to eq(0)
  end
  end

  context "more tests 6" do
  # "The user token and its claims, the signing key setup, the service credential, and the fail-closed `503 reference_unavailable` stay as they are."
  it "refuses a reference read with no service token through the gate and the full Rails app" do
    listener = Rack::MockRequest.new(described_class.new(Rails.application, routes: Rails.application.routes))

    response = listener.get("http://127.0.0.1/internal/v1/companies/1/reference")
    wrong_token = listener.get("http://127.0.0.1/internal/v1/companies/1/reference",
                               "HTTP_AUTHORIZATION" => "Bearer not-the-service-token")

    expect([response.status, JSON.parse(response.body)]).to eq([401, { "reason" => "unauthorized" }])
    expect([wrong_token.status, JSON.parse(wrong_token.body)]).to eq([401, { "reason" => "unauthorized" }])
  end
  end

  context "more tests 7" do
  it "refuses a non-GET method on the reference path without reaching the app" do
    reached = []
    inner = ->(env) { reached << env["REQUEST_METHOD"]; [200, { "content-type" => "application/json" }, ["{}"]] }
    gate = described_class.new(inner, routes: Rails.application.routes)

    %w[POST PUT PATCH DELETE].each do |method|
      status, _headers, body = gate.call(Rack::MockRequest.env_for("/internal/v1/companies/1/reference", method:))
      text = +""
      body.each { |part| text << part }

      expect(status).to eq(404), "#{method} was not refused"
      expect(JSON.parse(text)).to eq("reason" => "not_found")
    end
    expect(reached).to be_empty
  end
  end

  context "more tests 8" do
  it "refuses user and sibling internal routes even when the reference path is smuggled into the query or a suffix" do
    reached = []
    inner = ->(env) { reached << env["PATH_INFO"]; [200, { "content-type" => "application/json" }, ["{}"]] }
    gate = described_class.new(inner, routes: Rails.application.routes)
    requests = [
      ["GET", "/api/v1/timesheet_entry?next=/internal/v1/companies/1/reference"],
      ["GET", "/internal/v1/companies/1/reference/extra"],
      ["GET", "/internal/v1/companies/1/reference/../../../../api/v1/timesheet_entry"],
      ["POST", "/internal/v1/timekeeping/entry-snapshots"],
      ["GET", "/"]
    ]

    requests.each do |method, path|
      status, = gate.call(Rack::MockRequest.env_for(path, method:))

      expect(status).to eq(404), "#{method} #{path} was let through"
    end
    expect(reached).to be_empty
  end
  end
end
