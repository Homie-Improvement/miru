# frozen_string_literal: true

require "rack/mock"
require "uri"

module MCP
  module Miru
    class ApiProxy
      Result = Struct.new(:status, :headers, :body, :json, keyword_init: true) do
        def success?
          status.to_i.between?(200, 299)
        end

        def to_h
          {
            "status" => status,
            "headers" => headers,
            "body" => body,
            "json" => json
          }
        end

        def self.from_h(hash)
          new(
            status: hash["status"],
            headers: hash["headers"],
            body: hash["body"],
            json: hash["json"]
          )
        end
      end

      IDEMPOTENCY_KEY_HEADER = "HTTP_IDEMPOTENCY_KEY"
      # A tool's idempotency key comes from the model client's arguments, so
      # only a plain token of visible ASCII characters is forwarded. Anything
      # else, such as a value carrying a line break, could smuggle another
      # header into the request.
      FORWARDABLE_IDEMPOTENCY_KEY = /\A[\x21-\x7E]{1,255}\z/

      class << self
        # idempotency_key is sent as the request's Idempotency-Key header when
        # it is a forwardable token, so a tool call re-sent with the same key
        # is replayed by the app; any other value is dropped and the request
        # goes out with no key.
        # :reek:LongParameterList
        def request(method:, path:, authorization:, params: nil, body: nil, idempotency_key: nil)
          full_path = build_path(path:, params:)
          request_options = request_headers(authorization:, idempotency_key:)
          request_options["miru.event_source"] = "mcp"
          request_options[:input] = JSON.generate(body) if body.present?

          response = Rack::MockRequest.new(Rails.application).request(method.to_s.upcase, full_path, request_options)
          response_body = response.body.to_s

          Result.new(
            status: response.status,
            headers: response.headers.to_h,
            body: response_body,
            json: parse_json(response_body)
          )
        end

        private

          def build_path(path:, params:)
            return path if params.blank?

            query = Rack::Utils.build_query(params.compact_blank)
            return path if query.blank?

            "#{path}?#{query}"
          end

          # Callers cannot add headers: the Host always comes from the configured base URL,
          # never from the request that triggered the tool call. The one header a caller
          # supplies a value for is Idempotency-Key, and only as a checked token.
          def request_headers(authorization:, idempotency_key:)
            headers = {
              "HTTP_AUTHORIZATION" => authorization.to_s,
              "HTTP_ACCEPT" => "application/json",
              "CONTENT_TYPE" => "application/json",
              "HTTP_HOST" => configured_host
            }
            return headers unless forwardable_idempotency_key?(idempotency_key)

            headers.merge(IDEMPOTENCY_KEY_HEADER => idempotency_key)
          end

          def forwardable_idempotency_key?(idempotency_key)
            idempotency_key.is_a?(String) && FORWARDABLE_IDEMPOTENCY_KEY.match?(idempotency_key)
          end

          # AppBaseUrl.current is already validated as an absolute URL with a host.
          def configured_host
            uri = URI.parse(AppBaseUrl.current)

            if uri.port != uri.default_port
              "#{uri.host}:#{uri.port}"
            else
              uri.host
            end
          end

          def parse_json(response_body)
            return if response_body.blank?

            JSON.parse(response_body)
          rescue JSON::ParserError
            nil
          end
      end
    end
  end
end
