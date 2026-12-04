---
module: timekeeping reservations
date: 2026-12-04
problem_type: convention
component: testing_framework
severity: medium
audience: both
related_components:
  - authentication
  - api_layer
tags:
  - service-token
  - route-grants
  - access-matrix
  - negative-tests
applies_when:
  - A new route reuses an existing operation name in a route-to-operation map
  - An access test builds a credential that holds every grant except the tested route's
---

# Drop every route sharing the grant when building an "all but this route" credential

## Context

The reservation routes are guarded by a map from route to operation name. A service token lists operations, and a route is allowed only when the token holds that route's operation. Access tests prove the guard with a credential that holds "all but this route" and expect 403.

PR #699 added the `admit` route and mapped it to the existing `reservations.prepare` operation. It did not add a new name, because admit is prepare's check with no write. A new name would also have to join the background allowlist, which also lets callers skip the user entry rules. After that, two routes share one grant.

The old negative credential was built as `reservation_routes - [route]`. Leaving out `prepare` still granted `reservations.prepare` through `admit`, and leaving out `admit` still granted it through `prepare`. Correct authorization then lets both requests through, and the 403 expectation fails even though the code is right.

## Solution

Build the negative credential from the operations, not the route names. Leave out every route whose operation equals the tested route's operation:

```ruby
route_operation = ->(route) { Timekeeping::ReservationAccess::ROUTE_OPERATIONS.fetch(route.to_sym) }
other_grant_routes = reservation_routes.reject { |other| route_operation.call(other) == route_operation.call(route) }
```

In a spec that walks the map itself, loop over the distinct operations and expect `:ok` on every route that runs that operation:

```ruby
map.each_value.uniq.each do |granted_name|
  map.each do |route, route_operation|
    expected = route_operation == granted_name ? :ok : :forbidden
```

Also add a positive check that a token holding only the shared operation is allowed on the new route. That pins the sharing as a choice, so a later change that splits the grant fails a test.

## Why it matters

A route-name exclusion is correct only while each route has its own grant. When grants are shared, it either fails against correct code or, if someone "fixes" the failure by loosening the guard, hides a real hole. Building the exclusion from operations keeps the negative test true however routes group under grants.

## Evidence

PR #699:

- `timekeeping/app/services/timekeeping/reservation_access.rb` and `app/services/timekeeping/local_owner/service_access.rb` map `admit: "reservations.prepare"`. Their comments give the allowlist reason for not adding a new name.
- `timekeeping/spec/requests/v1/reservations_auth_3_spec.rb` changes the "all but this route" credential from `reservation_routes - [route]` to `other_grant_routes`, built from `ReservationAccess::ROUTE_OPERATIONS`.
- `spec/services/timekeeping/local_owner_service_access_spec.rb` now loops over `map.each_value.uniq` and expects `:ok` on each route whose operation matches the grant.
- `spec/support/timekeeping/fake_timekeeping.rb` adds `SERVICE_ROUTE_GRANTS = { "admit" => "prepare" }` for services arranged with route names as operations.
- `spec/contracts/timekeeping/reservations_examples.rb` adds "is allowed for a service granted only the prepare operation", and `timekeeping/spec/requests/v1/reservations_admit_spec.rb` checks that a prepare-only token is allowed on admit.
