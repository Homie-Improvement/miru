---
module: spec/support/timekeeping
date: 2026-12-02
problem_type: convention
component: testing_framework
severity: medium
audience: both
related_components:
  - timekeeping
  - rspec
tags:
  - prism
  - static-spec-check
  - switches-owner
  - fail-closed
  - meta-spec
applies_when:
  - Writing a Prism scan that must prove no spec example writes given columns
  - Changing TimekeepingOwnerSwitchExamples.owner_switch? or a similar write detector
---

# Flag opaque writes on the target model, and only on the target model, in static column-write scans

## Context

`TimekeepingOwnerSwitchExamples` reads the thirteen entry-side spec files without loading them. It reports any example that switches the Timekeeping owner in its own body without the `:switches_owner` tag. The tag matters because `bin/timekeeping-demo regression` runs untagged examples once in each of three ownership states. An example that switches the owner itself leaves the state it was run to prove.

An empty result from the scan is the evidence that no example needs the tag. So the scan has two ways to fail:

- **Too narrow.** It matches only literal keys, like `update_columns(owner: "timekeeping")`. Then `TimekeepingOwnership.current.update_columns(**ownership, handoff_step: nil)` or `TimekeepingOwnership.update_all(columns)` can change `owner` and still pass as clean. The repository already writes ownership both ways.
- **Too broad.** It matches the column name on any receiver. Then `project.update!(owner: user)` or `unrelated.owner = "someone"` is flagged. A developer adds `:switches_owner` to silence it, and the example drops out of all three state runs. Coverage is lost for nothing.

The first version of the scan had both problems.

## Solution

Decide in two steps, receiver first, then columns:

1. **Receiver.** Count a write only when the receiver's source names the target model (`TimekeepingOwnership`), or when the receiver is a local variable that the example assigned from an expression naming it (`ownership = TimekeepingOwnership.current`). `ownership_receiver?` and `ownership_aliases` do this.
2. **Columns.** On that receiver, flag the write when a column is a known owner column (`owner`, `monolith_store`), **or** when a column cannot be read from source. For hash-taking writes (`update`, `update!`, `update_columns`, `update_all`, `assign_attributes`, `create`, `create!`), any argument that is not an all-literal-key hash counts. For `update_column` and `update_attribute`, a non-literal first argument counts.

Writes that name only other columns stay unflagged, such as `update_columns(generation: 3)` or `handoff_step:`. Matchers such as `include(owner: ...)` and `have_attributes(owner: ...)` only read the columns, so they are not write methods and stay unflagged too.

Pin each side in the meta spec with inline source and exact line numbers:

- a positive case for each opaque form;
- a negative case for other records' literal and opaque writes (`entry.update!(params)`);
- a case where one call sets `generation` and `owner` together, which must still be flagged.

## Why it matters

A check that proves absence is only as strong as what it refuses to call clean. Treating an unreadable argument as clean makes a green meta spec mean nothing. Matching by column name alone has its own cost: false positives push developers to add tags, and each tag removes real regression coverage. The receiver rule keeps fail-closed handling from spreading to every model that has an `owner` column.

The scan reads source only. A switch made inside a helper or service that the example calls is still not seen, and such an example needs the tag added by hand. The module header says so.

## Evidence

- PR #629 adds `spec/support/timekeeping/owner_switch_examples.rb`. In it, `owner_switch?` combines `ownership_receiver?` with `literal_owner_hash?` / `!literal_hash?` for `COLUMN_WRITE_METHODS`, and `owner_column?` / `!literal_column?` for `SINGLE_COLUMN_WRITE_METHODS`.
- `spec/meta/timekeeping_owner_switch_examples_spec.rb` in PR #629 pins both sides. The example "flags ownership-row writes whose columns are not literal, but not other models' opaque writes" expects lines `[3, 4, 5]` and leaves `entry.update!(params)` and the generation-only write unflagged. The example "does not flag owner writes on records other than the ownership row" expects `[]` for `project.update!(owner: user)`, `unrelated.owner = "someone"` and `client.update_column(:owner, user)`.
- Review of PR #629 found both gaps. Before the receiver fix, a one-line run on `project.update!(owner: user)` printed one violation and exited 1. After the fix, it printed `[]` and exited 0. After the opaque-write fix, the meta specs ran with 54 examples and 0 failures.
