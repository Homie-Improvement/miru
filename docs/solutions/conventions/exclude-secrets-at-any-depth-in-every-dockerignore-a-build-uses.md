---
module: docker images
date: 2026-12-04
problem_type: convention
component: infrastructure
severity: high
audience: both
related_components:
  - ci
  - timekeeping
tags:
  - dockerignore
  - docker
  - secrets
  - build-context
  - sentinel-files
applies_when:
  - Adding or editing a .dockerignore or a Dockerfile-specific ignore file
  - Adding a Dockerfile that uses `COPY . .` or copies a nested tree
  - Changing the image leak check in .github/workflows/image-build.yml
---

# Exclude secrets at any depth in every ignore file a build uses

## Context

This repository builds two images from the repository root. They do not read the same ignore rules:

- `Dockerfile` uses the root `.dockerignore`.
- `timekeeping/Dockerfile` uses `timekeeping/Dockerfile.dockerignore`. When a Dockerfile-specific ignore file exists, Docker uses it **instead of** the root file. None of the root file's rules apply to that build.

The old rules had two gaps:

- The root file held `/.bundle`, `/.env*`, `/config/master.key` and `/config/credentials/*.key`. A leading `/` matches only at the root. `COPY . .` copies `timekeeping/` into `/rails`, so a developer's `timekeeping/.bundle/config` reached the monolith image. That file can hold private gem registry credentials.
- The Timekeeping file held `**/config/master.key` and `**/config/credentials/*.key`. These rules work at any depth, but only inside a `config` directory. A `timekeeping/master.key` or `timekeeping/credentials/development.key` still reached `/app`.

## Solution

Put the same five any-depth rules in **every** ignore file a build reads:

```
**/.bundle
**/.env*
**/master.key
**/credentials/*.key
**/*.pem
```

Prevent a regression with fake test files called sentinels. Write them before the build at each kind of path the rules must cover. The workflow writes them at the root, under `config/`, nested under `timekeeping/`, and outside any `config/` directory (`timekeeping/master.key`, `timekeeping/credentials/ci.key`). After the image loads, a `find` over the image root fails the job on any match. The `find` pattern is `-path "*/credentials/*.key"`, not `*/config/credentials/*.key`, so it also catches keys outside `config`.

A sentinel that matches only the paths the old rules already covered proves nothing. Each sentinel must sit at a path that a narrower rule would let through.

## Why it matters

An ignore rule that looks like it works at any depth can still leak a key. A key or registry credential inside an image is readable by anyone who receives the image. A build log stays green unless something looks for the file. Adding a new Dockerfile-specific ignore file silently removes every root rule for that build. Copy the secret rules into the new file when you create it.

## Evidence

- PR #698 adds the five `**/` rules to `.dockerignore`. Its new comment explains that the root rules match only at the root and that `COPY . .` copies nested trees.
- PR #698 widens `timekeeping/Dockerfile.dockerignore` from `**/config/master.key` and `**/config/credentials/*.key` to `**/master.key` and `**/credentials/*.key`. It also rewrites the header to say that none of the root file's rules apply to that build.
- `.github/workflows/image-build.yml` writes eleven sentinels in its "Write sentinel config, key and env files" step and runs a `find` with `-path "*/credentials/*.key"` in its leak-check step.
- `spec/meta/image_build_workflow_spec.rb` ("image build workflow leak sentinels and ignore rules") compares the sentinel list with the full set of eleven files. It also requires both ignore files to hold all five rules. When the `timekeeping/master.key` sentinel was removed, or the Timekeeping rule was narrowed back to `**/config/master.key`, the matching example failed (1 example, 1 failure each).
