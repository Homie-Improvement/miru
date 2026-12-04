# frozen_string_literal: true

require "rails_helper"
require "rack/mock"

RSpec.describe Timekeeping::ReferenceListenerGate do
  # "The user token and its claims, the signing key setup, the service credential, and the fail-closed `503 reference_unavailable` stay as they are."
  it "keeps the service-token refusal for a user bearer token sent to the gated reference route" do
    company = create(:company)
    previous = ENV.fetch("TIMEKEEPING_SERVICE_TOKEN", nil)
    ENV["TIMEKEEPING_SERVICE_TOKEN"] = "service-#{SecureRandom.hex(24)}"
    gate = described_class.new(Rails.application, routes: Rails.application.routes)
    client = Rack::MockRequest.new(gate)

    [nil, "Bearer user-#{SecureRandom.hex(12)}"].each do |authorization|
      headers = authorization ? { "HTTP_AUTHORIZATION" => authorization } : {}
      response = client.get("/internal/v1/companies/#{company.id}/reference", headers)

      expect(response.status).to eq(401)
      expect(JSON.parse(response.body)).to eq("reason" => "unauthorized")
    end
  ensure
    previous.nil? ? ENV.delete("TIMEKEEPING_SERVICE_TOKEN") : ENV["TIMEKEEPING_SERVICE_TOKEN"] = previous
  end
end
