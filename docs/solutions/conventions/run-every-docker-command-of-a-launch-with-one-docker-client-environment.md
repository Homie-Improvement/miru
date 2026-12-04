---
module: timekeeping_demo
date: 2026-12-04
problem_type: convention
component: development_workflow
severity: high
audience: both
related_components:
  - spec/support/timekeeping
  - lib/timekeeping_demo/image_builder.rb
  - lib/timekeeping_demo/supervisor.rb
tags:
  - docker
  - docker-host
  - container-lifecycle
  - timekeeping-demo
applies_when:
  - Code builds, runs, lists or removes Docker containers from more than one class or helper
  - A caller can pass an environment that selects a Docker daemon with DOCKER_HOST or DOCKER_CONTEXT
  - A test harness checks for running containers and then removes leftovers
---

# Run every Docker command of a launch with one Docker client environment

## Context

The demo launcher talks to Docker in many places. `ImageBuilder` runs `docker build` and `docker image inspect`. `Supervisor` runs `docker run`, `docker rm -f` and `docker stop`. The spec harness runs `docker ps`, `docker kill` and `docker rm`.

The change assumes the Docker client picks its daemon from its own environment (`DOCKER_HOST`, `DOCKER_CONTEXT`, `DOCKER_CONFIG` and similar keys); that is why `DOCKER_CLIENT_KEYS` lists them. On that assumption, if each piece reads `ENV` on its own while `docker run` uses the caller's settings, one launch can build an image on one daemon and run it on another. Worse, cleanup can remove a same-named container on the wrong daemon. In review, this showed up twice: once in the launcher's builder and cleanup, and once in the harness, where the "is a runtime still running?" check used `ENV` but the leftover removal used the caller's env.

## Solution

Keep one function that decides the Docker client environment, and pass its result to every Docker call of the launch. In PR #706 that function is `RuntimePlan.docker_client_env(caller_env)`, which slices `DOCKER_CLIENT_KEYS` (`PATH HOME DOCKER_HOST DOCKER_CONFIG DOCKER_CONTEXT DOCKER_TLS_VERIFY DOCKER_CERT_PATH XDG_RUNTIME_DIR`).

- `CLI.start` computes it once and hands it to both `ImageBuilder.new(root:, docker_env:)` and `Supervisor.docker_client(docker_env)`.
- Each Docker call runs with `unsetenv_others: true`, so nothing from the launcher's own environment leaks in.
- In the harness, `IntegratedRuntime.start` calls `refuse_if_running!(root:, env:)` with the same `env` that `clear_leftovers!` uses, so detection and removal ask the same daemon.

Test it with a fake `docker` program on `PATH` that logs `$DOCKER_HOST` for every call, while the test process's own `ENV` names a different host. Every logged line must name the selected host.

## Why it matters

The failure is silent. Each piece passes its own unit tests because each uses whatever `ENV` holds. The harm shows only when a developer or CI job points the demo at another daemon. Then a live check can say "nothing running" on the wrong daemon, and cleanup can delete containers that another run still owns.

A component built on its own may still default to `ENV`; that is fine for direct use. The rule is that the launcher, not each component, chooses the environment and passes it down.

## Evidence

- PR #706 adds `RuntimePlan.docker_client_env` and `DOCKER_CLIENT_KEYS` in `lib/timekeeping_demo/runtime_plan.rb`.
- `lib/timekeeping_demo/cli.rb` `start` passes `docker_env` to `ImageBuilder.new` and to `default_supervisor`, which calls `Supervisor.docker_client(docker_env)`.
- `lib/timekeeping_demo/image_builder.rb` and `lib/timekeeping_demo/supervisor.rb` run docker with the given env and `unsetenv_others: true`.
- `spec/support/timekeeping/integrated_runtime.rb` changes `start` to call `refuse_if_running!(root:, env:)`, with a comment that it must ask the daemon whose containers `clear_leftovers!` removes.
- `spec/lib/timekeeping_demo/image_builder_spec.rb` and `spec/lib/timekeeping_demo/supervisor_spec.rb` each add an example with a logging fake `docker` that expects `unix:///selected.sock` while `ENV` holds `unix:///ambient.sock`. `spec/lib/timekeeping_demo/cli_spec.rb` checks the launcher passes the same `docker_env` to both.
- The recorded launch check for PR #706 logged `build`, `image`, `rm` and `run` all with `unix:///selected.sock`.
