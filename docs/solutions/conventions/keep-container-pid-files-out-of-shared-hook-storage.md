---
module: timekeeping_demo
date: 2026-12-04
problem_type: convention
component: development_workflow
severity: high
audience: both
related_components:
  - timekeeping
  - spec/support/timekeeping
tags: []
applies_when:
  - Moving a server from host processes into disposable containers
  - Sharing temporary files between web and worker containers
  - Testing restarts through a harness that removes leftover files
---

# Keep container PID files out of shared hook storage

## Context

The Timekeeping web server and relay worker need shared files to coordinate relay pauses. Sharing the application's entire `tmp` directory also preserved the server's process ID (PID) file after container removal.

The diagnosed restart failure was more specific than an ordinary stale file. The Timekeeping server ran as PID 1 in each container. A retained file containing `1` therefore named the replacement server itself. A check for whether that process existed could not distinguish the old server from its replacement.

The live harness removed the file before starting again. That cleanup concealed the failure users reached through `bin/timekeeping-demo up timekeeping` alone.

## Solution

Give each file the lifetime its meaning requires. Keep relay controls shared across Timekeeping containers, but keep the server PID file inside the disposable container.

PR #706 proposes this Timekeeping process command:

```text
timekeeping_web: bin/rails server --binding 127.0.0.1 --port ${TIMEKEEPING_PORT} --pid /tmp/timekeeping-demo.pid
```

The shared hook directory remains `/app/timekeeping/tmp`. The server PID file instead lives under `/tmp`, outside that mount.

Remove harness-only PID deletion when the launcher no longer needs it. A restart check must exercise the launcher's own recovery, without repairing its files first.

## Why it matters

A process number identifies a process only within its process namespace. Keeping that number across replacement containers does not preserve its meaning. In this case, the stale value identified a live but different server and prevented startup.

Sharing hook files and preserving server identity are different requirements. Separating their storage lifetimes avoids special cleanup that works only in tests.

## Evidence

- PR #706 changes `Procfile.timekeeping` from `tmp/pids/timekeeping-demo.pid` to `/tmp/timekeeping-demo.pid`.
- `lib/timekeeping_demo/runtime_plan.rb` retains the Timekeeping bind mount at `/app/timekeeping/tmp` for shared hook files.
- `spec/support/timekeeping/integrated_runtime.rb` removes `TIMEKEEPING_PID_FILE` and its leftover-file deletion. `spec/support/timekeeping/integrated_runtime_independent.rb` removes the restart-time deletion too.
- The recorded command-rendering check for PR #706 returned `--pid /tmp/timekeeping-demo.pid`. This verifies the selected path, not a completed restart against Docker.
