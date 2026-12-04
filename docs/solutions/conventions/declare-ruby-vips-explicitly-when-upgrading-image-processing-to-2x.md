---
module: active_storage
date: 2026-12-04
problem_type: convention
component: dependencies
severity: medium
audience: both
related_components:
  - ci
  - testing_framework
tags:
  - image-processing
  - ruby-vips
  - libvips
  - active-storage
  - dependency-upgrade
applies_when:
  - Upgrading image_processing from 1.x to 2.x
  - Removing or reviewing gems that the Gemfile.lock drops after a Bundler update
  - Adding a spec that generates an Active Storage variant in CI
---

# Declare ruby-vips explicitly when upgrading image_processing to 2.x

## Context

image_processing 1.x pulled in both `mini_magick` and `ruby-vips` as dependencies. In 2.x it depends on neither. Active Storage's default variant processor is `:vips`, and it needs the `ruby-vips` gem. So a plain `bundle update image_processing` drops `ruby-vips` from `Gemfile.lock`, and the app still boots.

The break shows up only when a variant is first generated, because Active Storage processes variants lazily. A spec that only checks the logo redirect passes on both versions and hides it.

## Solution

- Declare the gem yourself: `gem "ruby-vips", "~> 2.3", require: false`.
- Keep `require: false`. `ImageProcessing::Vips` requires `vips` when it processes a variant. Requiring it at boot would make the libvips system library mandatory for every process, including ones that never touch images.
- Code that needs `Vips` outside variant processing, such as a spec that reads image dimensions, must `require "vips"` itself.
- Install libvips on any CI runner that generates a real variant (`sudo apt-get install -y libvips42` on the Ubuntu runner). The runner image does not ship it.
- Prove the upgrade with a spec that follows the representation redirect and checks the stored variant's size, not only the redirect status.

## Why it matters

Without the explicit gem, a security bump to image_processing turns every logo resize into a runtime error in production while CI stays green. Requiring ruby-vips at boot instead would crash workers and consoles on hosts without libvips. The explicit `require: false` line keeps both risks away.

## Evidence

PR #679:

- `Gemfile.lock`: `image_processing (1.12.2)` with `mini_magick` and `ruby-vips` dependencies becomes `image_processing (2.2.2)` with none; `mini_magick (4.12.0)` is removed; `ruby-vips (~> 2.3)` is added under DEPENDENCIES.
- `Gemfile`: adds `gem "ruby-vips", "~> 2.3", require: false` with a comment that 2.x no longer depends on ruby-vips and that requiring it at boot would make libvips mandatory for every process.
- `.github/workflows/validations.yml`: adds an `Install libvips` step running `sudo apt-get install -y libvips42`, commented that the runner image does not ship libvips.
- `spec/requests/companies/logo_spec.rb`: adds `require "vips"` because the gem is not required at boot, and examples that follow the redirect and assert the stored variant is `[72, 72]`.
