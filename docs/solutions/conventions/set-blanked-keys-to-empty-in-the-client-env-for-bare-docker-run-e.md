---
module: timekeeping_demo
date: 2026-12-04
problem_type: convention
component: development_workflow
severity: high
audience: both
related_components:
  - lib/timekeeping_demo/runtime_plan.rb
tags:
  - docker
  - credentials
  - environment-isolation
  - dotenv
applies_when:
  - Passing secrets into a container with a bare `-e KEY` so the value stays off the command line
  - A key must be empty inside the container so an image ENV or a dotenv file cannot fill it
---

# Set blanked keys to empty in the client env for bare `docker run -e KEY`

## Context

Any local user can read a value on a command line. So PR #706 passes each container key as a bare `-e KEY`. The change relies on the Docker client copying the value from its own environment.

The catch is an assumption the change states in a comment in `runtime_plan.rb` but does not test against a real Docker client. The assumption is that `-e KEY` forwards nothing when `KEY` is missing from the client's environment. The change also assumes the container would then get whatever the image's `ENV` or a dotenv file says. No test in the change boots a container to show this. For the monolith, keys such as `TIMEKEEPING_DATABASE_URL`, `PGUSER`, `PGPASSWORD` and `PGHOST` are blanked on purpose, so a local `.env` cannot give it Timekeeping's database credential. If those assumptions hold, leaving the keys out would undo that.

## Solution

- Build the container environment first, with every blanked key set to `""`.
- Render one `-e KEY` per key in that environment, never `-e KEY=VALUE` and never `--env-file`.
- Spawn the client with that environment merged with the Docker client's own keys, which are never forwarded.
- Test both sides: every key after `-e` must exist in the spawn env, and no argv element may contain a secret value. Report leak checks as booleans so a failing test does not print the secret.

## Why it matters

"Not set" and "set to empty" look the same in a quick review, but this change treats them as different. It assumes an empty value overrides the image and dotenv, and that an absent one lets them win. A missing blank turns an isolation rule into a silent leak path.

## Evidence

- PR #706, `lib/timekeeping_demo/runtime_plan.rb`: `environment` sets each `blanked` key to `""`, with a comment that docker forwards nothing for `-e KEY` when KEY is absent. `container_spec` renders `["-e", key]` for each key and merges client env with container env into `ProcessSpec#env`.
- `spec/lib/timekeeping_demo/runtime_plan_spec.rb` adds an example asserting `forwarded - spec.env.keys` is empty, that no forwarded key contains `=`, and that monolith specs forward `PGUSER`, `PGPASSWORD`, `PGHOST` and `TIMEKEEPING_DATABASE_URL` with values `""`.
- The same spec file checks that no prepare or process argv element contains a credential or database password.
- Docker's handling of a bare `-e KEY` is the assumption stated in the `runtime_plan.rb` comment; the change does not verify it against a running container.
