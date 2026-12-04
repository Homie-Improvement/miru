# frozen_string_literal: true

require "rails_helper"

RSpec.describe MCP::Miru::ApiProxy do
  describe "Host header" do
    let(:sent_hosts) { [] }

    around do |example|
      with_app_base_url(env: nil, default: "https://boot-check.test") { example.run }
    end

    before do
      allow_any_instance_of(Rack::MockRequest).to receive(:request) do |_mock, _verb, _path, options|
        sent_hosts << options["HTTP_HOST"]
        Rack::MockResponse.new(200, { "content-type" => "application/json" }, "{}")
      end
    end

    def proxy_get
      described_class.request(method: :get, path: "/api/v1/clients", authorization: "Bearer token")
    end

    it "sends the host and non-default port of the swapped config.x.default_base_url when APP_BASE_URL is unset" do
      ENV.delete("APP_BASE_URL")

      Rails.configuration.x.default_base_url = "https://boot-check.test"
      proxy_get
      Rails.configuration.x.default_base_url = "http://boot-check.test:4000"
      proxy_get

      expect(sent_hosts).to eq(["boot-check.test", "boot-check.test:4000"])
    end

    # Before this change a blank APP_BASE_URL sent no Host at all.
    it "sends the config.x.default_base_url host with its port when APP_BASE_URL is blank" do
      ENV["APP_BASE_URL"] = ""
      Rails.configuration.x.default_base_url = "http://boot-check.test:4000"

      proxy_get

      expect(sent_hosts).to eq(["boot-check.test:4000"])
    end

    it "sends the host and port of a set APP_BASE_URL ahead of config.x.default_base_url" do
      ENV["APP_BASE_URL"] = "https://app.miru.so:8443"
      Rails.configuration.x.default_base_url = "https://boot-check.test"

      proxy_get

      expect(sent_hosts).to eq(["app.miru.so:8443"])
    end

    # A caller that passes its own Host must not be able to replace the configured one, so the
    # proxy no longer accepts request headers at all.
    it "refuses a caller-supplied headers keyword so no caller can replace the configured Host" do
      expect {
        described_class.request(
          method: :get, path: "/api/v1/users/_me", authorization: "Bearer token",
          headers: { "Host" => "attacker.test" }
        )
      }.to raise_error(ArgumentError, /headers/)

      expect(sent_hosts).to be_empty
    end
  end

  context "more tests 2" do
    around do |example|
      with_app_base_url(env: nil, default: "https://boot-check.test") { example.run }
    end

    it "forwards a well-formed tool idempotency key as the Idempotency-Key header while Host and Authorization stay fixed" do
      ENV.delete("APP_BASE_URL")
      Rails.configuration.x.default_base_url = "https://boot-check.test"
      sent = []
      allow_any_instance_of(Rack::MockRequest).to receive(:request) do |_mock, _verb, _path, options|
        sent << options
        Rack::MockResponse.new(201, { "content-type" => "application/json" }, "{}")
      end

      # "The MCP proxy sends no `Idempotency-Key` (`app/mcp/api_proxy.rb:64-71`), so its own tool key never reaches the gateway."
      described_class.request(
        method: :post, path: "/api/v1/cli/timesheet_entries", authorization: "Bearer token",
        body: { "note" => "x" }, idempotency_key: "tool-key-1"
      )

      expect(sent.size).to eq(1)
      expect(sent.first["HTTP_IDEMPOTENCY_KEY"]).to eq("tool-key-1")
      expect(sent.first["HTTP_HOST"]).to eq("boot-check.test")
      expect(sent.first["HTTP_AUTHORIZATION"]).to eq("Bearer token")
    end
  end

  context "more tests 3" do
    around do |example|
      with_app_base_url(env: nil, default: "https://boot-check.test") { example.run }
    end

    it "drops a tool idempotency key holding a newline, over 255 characters or blank instead of sending it as a header" do
      ENV.delete("APP_BASE_URL")
      Rails.configuration.x.default_base_url = "https://boot-check.test"
      sent = []
      allow_any_instance_of(Rack::MockRequest).to receive(:request) do |_mock, _verb, _path, options|
        sent << options
        Rack::MockResponse.new(201, { "content-type" => "application/json" }, "{}")
      end

      # The tool argument comes from the model client and is untrusted, so a value that is not a
      # plain bounded token must never reach the request as a header.
      ["k1\r\nHost: attacker.test", "a" * 300, "", "   "].each do |bad_key|
        described_class.request(
          method: :post, path: "/api/v1/cli/timesheet_entries", authorization: "Bearer token",
          body: { "note" => "x" }, idempotency_key: bad_key
        )
      end

      expect(sent.size).to eq(4)
      sent.each do |options|
        expect(options).not_to have_key("HTTP_IDEMPOTENCY_KEY")
        expect(options["HTTP_HOST"]).to eq("boot-check.test")
        expect(options["HTTP_AUTHORIZATION"]).to eq("Bearer token")
      end
    end
  end

  context "more tests 4" do
    it "forwards a valid tool idempotency key as the Idempotency-Key header and drops malformed ones" do
      sent = []
      allow_any_instance_of(Rack::MockRequest).to receive(:request) do |_mock, _verb, _path, options|
        sent << options
        Rack::MockResponse.new(200, { "content-type" => "application/json" }, "{}")
      end

      with_app_base_url(env: nil, default: "https://boot-check.test") do
        # "The MCP proxy sends no `Idempotency-Key` (`app/mcp/api_proxy.rb:64-71`), so its own tool key never reaches the gateway."
        ["k1", "bad\r\nHost: attacker.test", "x" * 300, ""].each do |key|
          described_class.request(method: :post, path: "/api/v1/cli/timesheet_entries", authorization: "Bearer token",
                                  body: { note: "mcp" }, idempotency_key: key)
        end
      end

      expect(sent.pluck("HTTP_IDEMPOTENCY_KEY")).to eq(["k1", nil, nil, nil])
      expect(sent.pluck("HTTP_HOST").uniq).to eq(["boot-check.test"])
      expect(sent.pluck("HTTP_AUTHORIZATION").uniq).to eq(["Bearer token"])
    end
  end

  context "more tests 5", "Idempotency-Key forwarding" do
    it "forwards a plain tool key as Idempotency-Key and drops a key carrying a newline or over 255 characters" do
      sent = []
      allow_any_instance_of(Rack::MockRequest).to receive(:request) do |_mock, _verb, _path, options|
        sent << options.slice("HTTP_IDEMPOTENCY_KEY", "HTTP_HOST", "HTTP_AUTHORIZATION")
        Rack::MockResponse.new(200, { "content-type" => "application/json" }, "{}")
      end
      post = lambda do |key|
        described_class.request(method: :post, path: "/api/v1/cli/timesheet_entries", authorization: "Bearer token",
                                body: { "note" => "x" }, idempotency_key: key)
      end

      post.call("tool-key-1")
      post.call("tool-key-2\r\nHost: attacker.test")
      post.call("k" * 300)

      # "The MCP proxy sends no `Idempotency-Key` (`app/mcp/api_proxy.rb:64-71`), so its own tool key never reaches the gateway."
      expect(sent[0]["HTTP_IDEMPOTENCY_KEY"]).to eq("tool-key-1")
      # A malformed key is dropped, never sent as given, and cannot change any other header.
      expect(sent[1]).not_to have_key("HTTP_IDEMPOTENCY_KEY")
      expect(sent[2]).not_to have_key("HTTP_IDEMPOTENCY_KEY")
      expect(sent.pluck("HTTP_HOST").uniq.size).to eq(1)
      expect(sent.pluck("HTTP_HOST")).not_to include("attacker.test")
      expect(sent.pluck("HTTP_AUTHORIZATION").uniq).to eq(["Bearer token"])
    end
  end
end
