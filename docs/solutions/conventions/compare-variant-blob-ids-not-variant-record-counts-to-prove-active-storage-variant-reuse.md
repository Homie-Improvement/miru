---
module: active_storage
date: 2026-12-04
problem_type: convention
component: testing_framework
severity: low
audience: both
related_components:
  - active_storage
tags:
  - active-storage
  - variants
  - rspec
  - false-assurance
applies_when:
  - Writing a spec that claims an Active Storage variant is reused on a later request
  - Reviewing a test whose only proof of reuse is a variant_records count
---

# Compare variant blob ids, not variant record counts, to prove variant reuse

## Context

Active Storage stores one variant record per blob and transformation. A unique index on `(blob_id, variation_digest)` enforces that. So `variant_records.count` is 1 after any number of requests, whether Active Storage reused the stored variant or reprocessed it and replaced its blob. A reuse test that asserts only the count passes in both cases.

## Solution

Record the variant's blob id after the first request. After the second request, expect the same id. Keep the count check as well; it still catches a second record.

```ruby
follow_logo_representation(company)
first_variant_blob_id = company.reload.logo.variant(resize_to_fill: [72, 72]).image.blob.id

follow_logo_representation(company)

expect(company.logo.reload.variant_records.count).to eq(1)
expect(company.reload.logo.variant(resize_to_fill: [72, 72]).image.blob.id).to eq(first_variant_blob_id)
```

To check that the test can fail, destroy the variant record between the two requests. The count check should still pass and the blob id check should fail.

## Why it matters

Reprocessing a variant on every request costs CPU and storage writes. A test named for reuse that cannot detect reprocessing gives false assurance about exactly that cost.

## Evidence

PR #679, `spec/requests/companies/logo_spec.rb`: the example `reuses the stored logo variant when the logo is requested again` captures `first_variant_blob_id` and compares it after the second request. Its comment states that a unique index allows only one variant record per transformation, so the count alone cannot show reuse. Verification step to run: read the `active_storage_variant_records` index in `db/schema.rb` to confirm the unique `(blob_id, variation_digest)` index.
