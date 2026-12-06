---
module: timekeeping
date: 2026-12-06
problem_type: convention
component: testing_framework
severity: medium
audience: both
related_components:
  - api_layer
  - timekeeping_demo
tags:
  - rack-middleware
  - rackup
  - route-gate
  - listener
  - test-coverage
applies_when:
  - A separate listener's config.ru-style file mounts a middleware that limits which routes it answers
  - A readiness probe or spec checks the allowed route, which the app answers the same way with or without the gate
---

# Load the rackup file to prove a listener's route gate is mounted

## Context

PR #715 adds a second monolith process that answers only Timekeeping's reference read. The file `config/timekeeping_reference.ru` defines that process. It puts `Timekeeping::ReferenceListenerGate` in front of `Rails.application`. The gate is a Rack middleware that answers 404 `{"reason":"not_found"}` to every request except a GET of the company reference route. Without the gate, the listener would answer every user and internal route.

The first version tested the gate only by building it by hand around a stand-in app. Review found that deleting the `use Timekeeping::ReferenceListenerGate` line from the rackup would fail no test. The other checks could not catch it either:

- The readiness probe `reference_listener_ready?` waits for a 401 on `/internal/v1/companies/0/reference`. The app answers that same 401 with or without the gate.
- The live load spec sends writes only through the main web port.

## Solution

Add one example that builds the real listener from its rackup file and sends requests through it:

```ruby
listener = Rack::Builder.parse_file(Rails.root.join("config/timekeeping_reference.ru").to_s)
request = Rack::MockRequest.new(listener)

user_route = request.get("/api/v1/timesheet_entry", host)
expect(user_route.status).to eq(404)
expect(JSON.parse(user_route.body)).to eq("reason" => "not_found")

reference = request.get("/internal/v1/companies/#{create(:company).id}/reference", host)
expect(reference.status).to eq(401)
```

The first assertion matters most. Only the gate gives a 404 on a user route; the ungated app would give 401 there. The second assertion shows that the allowed route still reaches the app and its service-token check.

Keep the hand-built gate examples too. They cover the many refused methods and paths cheaply. The rackup example covers only the wiring.

## Why it matters

A security middleware is useful only if the server that runs uses it. Specs that build the middleware by hand prove its logic, not its wiring. Probes that check the allowed path see the same answer whether the gate is there or not, so they cannot tell the difference.

When you add a listener with a gate, ask: which request gets a different answer only when the gate is mounted? Assert that answer against the server as its own file builds it.

## Evidence

- PR #715 adds the example `is mounted by config/timekeeping_reference.ru in front of the app` to `spec/services/timekeeping/reference_listener_gate_spec.rb`. It loads the rackup with `Rack::Builder.parse_file` and expects 404 `not_found` on `GET /api/v1/timesheet_entry` and 401 `unauthorized` on the reference path.
- PR #715 adds `config/timekeeping_reference.ru`, which mounts the gate with `use Timekeeping::ReferenceListenerGate, routes: Rails.application.routes`.
- In `spec/support/timekeeping/integrated_runtime.rb`, PR #715 adds `reference_listener_ready?`, which counts `Net::HTTPUnauthorized` on the reference path as ready.
- A review finding on PR #715 recorded that removing the `use` line failed no test. The author's check ran `sed -i '/^use Timekeeping::ReferenceListenerGate/d' config/timekeeping_reference.ru` and then the new example. Result: `1 example, 1 failure: Expected 401 to eq 404`. With the file restored, the gate spec ran `4 examples, 0 failures`.
