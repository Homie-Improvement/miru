---
module: timekeeping_demo
date: 2026-12-04
problem_type: convention
component: testing_framework
severity: medium
audience: both
related_components:
  - development_workflow
tags:
  - docker
  - container-runtime
  - restart-proof
  - image-id
  - independent-deployment
applies_when:
  - A spec must prove that one application was redeployed from its image while another was not
  - Containers are started with a fixed --name and images are built with the build cache
---

# Prove a container redeploy by container IDs and the recorded image, not by names or a new image ID

## Context

The AC4 restart proof rebuilds and restarts one application as a Docker image. It must show that the restarted application really runs new containers, and that the other application did not move. Two checks look natural here, and both give the wrong answer:

- **Comparing container names.** The launcher starts each container with a fixed `--name`, such as `timekeeping-demo-timekeeping_web`. A replacement container gets the same name, so a name comparison cannot tell an old container from a new one.
- **Requiring a different image ID after the rebuild.** When the source has not changed, the build is answered from the build cache. That gives the same `sha256:` image ID, so this check fails a correct restart.

## Solution

Judge a restart from snapshots taken before and after it. Read each container's full ID and its image in the same `docker inspect` call. The format here is `{{.Id}} {{.State.Running}} {{.Image}}`. Use names only to find the containers.

For the application that stays up (the fixed side):
- its launcher pid and its container IDs, in order, are equal before and after;
- its recorded image is a real `sha256:` ID, and it is the same before and after;
- every container runs the recorded image.

For the restarted application:
- no container ID from before appears after, and the list after is not empty;
- its versions file was written at or after the moment the restart began;
- the record names a `sha256:` image, and every new container runs that image.

The image ID may be the same before and after the restart. A record that names an image no running container uses is the failure that matters.

## Why it matters

A proof that compares names passes even when the fixed application was quietly replaced. A proof that demands a new image ID fails on every rebuild of unchanged source, and the easy fix is to weaken it. The image match closes the remaining gap: a versions record that names an artifact which is not deployed is caught. The file's timestamp alone cannot catch that.

## Evidence

- PR #710 adds `spec/support/timekeeping/restart_verdict.rb`. Its header comment says names are never compared because a replacement container reuses the fixed `--name`. The comment on `restarted_failures` says a rebuild of unchanged source answers the same image ID from the build cache. `image_mismatches` fails any container whose image differs from the recorded one.
- In `spec/support/timekeeping/integrated_runtime_independent.rb`, `CONTAINER_STATE_FORMAT` becomes `"{{.Id}} {{.State.Running}} {{.Image}}"`, and `process_container_ids` returns `RestartVerdict::Container` values. `restart!` sets `restarted_version_rewritten` by comparing the versions file's mtime with the moment the restart began.
- `spec/lib/timekeeping_demo/restart_verdict_spec.rb` has the example "accepts a cached same-source rebuild whose image ID is unchanged when its containers are new and its version was rewritten". It also has examples that fail on a changed fixed container ID, a kept restarted container ID, and a container running an image other than the recorded one.
- The PR body explains the same reading of the issue's phrase "newly recorded version".
