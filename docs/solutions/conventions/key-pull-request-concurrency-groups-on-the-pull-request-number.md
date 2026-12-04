---
module: ci workflows
date: 2026-12-04
problem_type: convention
component: development_workflow
severity: low
audience: both
related_components:
  - github-actions
tags:
  - github-actions
  - concurrency
  - forks
  - pull-request
applies_when:
  - Adding a concurrency group with cancel-in-progress to a workflow triggered by pull_request
---

# Key pull request concurrency groups on the pull request number

## Context

A workflow's `concurrency` group with `cancel-in-progress: true` is meant to cancel an older run when a newer run in the same group starts. This change does not confirm that behaviour; it is an assumption about the CI platform.

A review of the image build workflow raised a concern about branch names. Two pull requests from different forks can use the same head branch name, such as `patch-1`. If the group is built from the branch name, both pull requests share one group. The reviewer's concern was that a push to one would then cancel the other's running checks, even though the other's commit was not replaced. This is the reviewer's reading of how the platform groups runs, and the change does not exercise it.

## Solution

Build the group from the pull request number, and fall back to the ref for events that have no pull request:

```yaml
concurrency:
  group: ${{ github.workflow }}-${{ github.event.pull_request.number || github.ref }}
  cancel-in-progress: true
```

The intent, as the workflow comment states it: a newer push to the same pull request cancels its older run, and a different pull request cannot. This rests on the same unconfirmed platform behaviour.

## Why it matters

A cancelled check does not let code merge unchecked. But the author must re-run it, and one contributor could keep cancelling another's check. The cost grows with slow jobs; each leg of the image build matrix has a 60-minute timeout.

## Evidence

- PR #698 adds `.github/workflows/image-build.yml` with this concurrency group. Its comment says the group uses the pull request number, not the branch name, because forks can share names.
- A review finding on PR #698 described two fork pull requests whose head branch is `patch-1` cancelling each other's image checks. The author answered it by keying the group on `github.event.pull_request.number || github.ref`, and checked the result with `grep -c "pull_request.number" .github/workflows/image-build.yml` (1 match) and the workflow spec run.
