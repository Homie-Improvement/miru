# frozen_string_literal: true

# The monolith process that answers Timekeeping's reference read
# (GET /internal/v1/companies/:company_id/reference) on a listener of its own.
# Timekeeping reads reference facts while the monolith web thread that
# forwarded the write is still waiting for Timekeeping's answer. With its own
# threads, that read never needs one of those waiting web threads.
# Timekeeping::ReferenceListenerGate refuses every other request.

require_relative "environment"

use Timekeeping::ReferenceListenerGate, routes: Rails.application.routes
run Rails.application
Rails.application.load_server
