---
module: ci workflows
date: 2026-12-04
problem_type: convention
component: testing_framework
severity: medium
audience: both
related_components:
  - github-actions
  - spec/meta
tags:
  - github-actions
  - matrix
  - meta-spec
  - workflow-check
applies_when:
  - Writing a spec that proves a workflow matrix covers required combinations
  - Editing the build step of .github/workflows/image-build.yml
---

# Require the build step to read the matrix when checking matrix coverage

## Context

`spec/meta/image_build_workflow_spec.rb` checks that the image build matrix covers four Dockerfile and platform pairs. The pairs are `Dockerfile` and `timekeeping/Dockerfile`, each on `linux/amd64` and `linux/arm64`. The first version of the spec read those pairs only from `strategy.matrix.include`.

That check measures only the matrix entries, not the builds. Suppose the build step sets `file: Dockerfile` and `platforms: linux/amd64` as fixed values. All four matrix entries are still present, and the spec passes. But each leg now builds the same image on the same platform. The arm64 and Timekeeping builds silently stop.

## Solution

Check both halves:

1. The matrix lists every required pair.
2. Every build step reads each covered field from the matrix.

The spec does the second half with `BUILD_MATRIX_INPUTS`. For each `docker/build-push-action` step, `file` must match `${{ matrix.dockerfile }}` and `platforms` must match `${{ matrix.platform }}`. If either value is fixed, the spec reports a problem. Each case has its own failing example.

This applies to any matrix spec. If a field is listed in the matrix but the step never reads it, the matrix entry claims a build that does not happen.

## Why it matters

The whole purpose of this workflow is to prove that each image builds on each CPU type. With a fixed Dockerfile or platform, the check stays green but no longer tests arm64 or the second image. That is the defect the workflow exists to catch.

## Evidence

- PR #698 adds `BUILD_MATRIX_INPUTS` and `image_build_matrix_input_problems` to `spec/meta/image_build_workflow_spec.rb`.
- The same file adds the examples "reports a build step whose file is fixed instead of read from the matrix" and "reports a build step whose platforms are fixed instead of read from the matrix".
- `.github/workflows/image-build.yml` passes `file: ${{ matrix.dockerfile }}` and `platforms: ${{ matrix.platform }}` to its build step.
- The author's recorded run after this fix reported 58 examples, 0 failures, including both fixed-value examples.
