# frozen_string_literal: true

module Timekeeping
  # Rack middleware for the monolith process that answers only Timekeeping's
  # reference read (config/timekeeping_reference.ru). That process has its own
  # threads, so a reference read never waits for a web thread that an entry
  # write forwarded to Timekeeping is holding.
  #
  # The gate lets through only a GET that the app's own routes send to the
  # company reference action. Every other request is answered 404 here and
  # never reaches the app, so this listener is not a second way into user
  # routes. The request that passes still meets Internal::V1::BaseController's
  # service-token check.
  class ReferenceListenerGate
    ALLOWED_METHOD = "GET"
    ALLOWED_CONTROLLER = "internal/v1/companies/references"
    ALLOWED_ACTION = "show"
    REFUSAL_BODY = JSON.generate(reason: "not_found").freeze

    # routes: the route set that decides where a request would go, normally
    # Rails.application.routes.
    def initialize(app, routes:)
      @app = app
      @routes = routes
    end

    def call(env)
      request = Rack::Request.new(env)
      return @app.call(env) if allowed?(request.request_method, request.path_info)

      [404, { "content-type" => "application/json" }, [REFUSAL_BODY]]
    end

    private

      def allowed?(method, path)
        return false unless method == ALLOWED_METHOD

        target = @routes.recognize_path(path, method:)
        target[:controller] == ALLOWED_CONTROLLER && target[:action] == ALLOWED_ACTION
      rescue ActionController::RoutingError
        false
      end
  end
end
