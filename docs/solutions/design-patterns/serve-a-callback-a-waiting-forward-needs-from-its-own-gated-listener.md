---
module: timekeeping
date: 2026-12-04
problem_type: design_pattern
component: infrastructure
severity: high
audience: both
related_components:
  - timekeeping_demo
  - api_layer
tags:
  - thread-starvation
  - deadlock
  - puma
  - rack-middleware
  - reference-read
applies_when:
  - A request handler forwards to another service and blocks until it answers
  - That other service calls back into the same app before it answers
  - Adding a new internal endpoint that another service calls during a forwarded write
---

# Serve a callback that a waiting forward needs from its own gated listener

## Context

An entry write goes from the monolith to Timekeeping. Before Timekeeping answers, it reads the company's reference facts back from the monolith (`GET /internal/v1/companies/{company_id}/reference`). The monolith web thread that forwarded the write waits for that answer the whole time.

Both legs used the same pool of monolith web threads. When every web thread was waiting on a forward, no thread was free to answer the reference read. Each forward then timed out after 5 s and the client got `503`, while Timekeeping could still commit the write. Issue #714 measured this at the shipped 2 processes x 5 threads: failures began at exactly 10 writers in flight.

## Solution

Answer the callback from a separate process with its own threads and its own database connection pool. Point the calling service at that process, and let it answer nothing else.

- `Procfile.timekeeping` adds `monolith_reference`, a Puma process on `127.0.0.1:${MONOLITH_REFERENCE_PORT}` running `config/timekeeping_reference.ru`.
- `RuntimePlan.own_keys` sets Timekeeping's `MONOLITH_REFERENCE_URL` to that port. `MONOLITH_SNAPSHOT_URL` stays on the web port, because the relay never calls it while a forward waits.
- `Timekeeping::ReferenceListenerGate` sits in front of `Rails.application`. It asks the app's own route table where a request would go, so no second copy of the routing exists:

```ruby
target = @routes.recognize_path(path, method:)
target[:controller] == ALLOWED_CONTROLLER && target[:action] == ALLOWED_ACTION
```

Any other method or route gets `404 {"reason":"not_found"}` and never reaches the app. A request that passes still goes through `Internal::V1::BaseController`'s service-token check, so authentication is not copied either.

Two cheaper options do not work:

- Adding threads or workers only moves the threshold. Enough writers in flight still fill every thread.
- A second server inside each web worker would still share that worker's connection pool. With several workers it would also need a port per worker or a shared socket.

## Why it matters

This is a circular wait. The caller holds a resource (a web thread) while it waits for work that needs the same kind of resource. Unit and request specs never show it, because they run far below the thread count. The failure is also costly: the client sees `503` while the write may already be committed.

A second listener is safe only if it is not a second way into the app. Gating it with `recognize_path` keeps the route table as the one source of truth. If the gate kept its own path pattern instead, `../` paths, extra suffixes or query tricks could get through when the routes change.

When you add a new callback that runs during a forwarded request, give it the same treatment: its own listener, its own pool, a route gate, and the normal auth check behind the gate.

## Evidence

- PR #715 adds `app/services/timekeeping/reference_listener_gate.rb`, `config/timekeeping_reference.ru` and `config/puma_timekeeping_reference.rb`. It also adds the `monolith_reference` line to `Procfile.timekeeping`.
- In `lib/timekeeping_demo/runtime_plan.rb`, PR #715 changes `MONOLITH_REFERENCE_URL` to `http://#{LOOPBACK}:#{ports.fetch(:monolith_reference)}`, and `MONOLITH_SNAPSHOT_URL` stays on `monolith_url`.
- `spec/services/timekeeping/reference_listener_gate_spec.rb` sends POST, PUT, PATCH and DELETE requests, user routes, a `/extra` suffix, a `../` traversal and a query-smuggled path. Each gets 404 and never reaches the inner app. The same spec shows that the reference read behind the gate still answers 401 without a valid service token and 200 with one.
- `docs/architecture/timekeeping-soa.md` section 11.1 explains the circular wait. It also records that no deploy target runs this listener.
