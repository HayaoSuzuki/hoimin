---
type: Playbook
title: Updating the Rust pin and minimum version
description: Stable updates, nightly validation, update PRs and distribution checks.
status: draft
sources:
- id: development
  resource: ../guides/contributing.md
  revision: 1bf6a599bd0328f96491e6b507bdb1cbc828376b
  working_tree: modified
  sha256: 0f1bdab76a191c6d601370a7d1e182e9f96465feb8c8fb42715ff72c6c69dea0
- id: pin
  resource: ../../../rust-toolchain.toml
  revision: 1bf6a599bd0328f96491e6b507bdb1cbc828376b
  working_tree: modified
  sha256: 73c7df0b2d56455ba02d2f20b7dee9e389c8074d38aac1473e94b7af0ca55529
- id: manifest
  resource: ../../../Cargo.toml
  revision: 1bf6a599bd0328f96491e6b507bdb1cbc828376b
  working_tree: modified
  sha256: 90ac7e2eeb5895bc8436f2346e990c9868dd78fe47aa6d638b275f6528d820a5
- id: ci
  resource: ../../../.github/workflows/ci.yml
  revision: 1bf6a599bd0328f96491e6b507bdb1cbc828376b
  working_tree: modified
  sha256: a24125cc1b58731f8edc16a22f73a676663490a35a5c310f0337c7184f6919fa
- id: fuzz
  resource: ../../../tools/ci_fuzz.py
  revision: 1bf6a599bd0328f96491e6b507bdb1cbc828376b
  working_tree: modified
  sha256: 22c337717b4ec91767f2e18d352eb97457309a7e6594b5e11f8b9368bf5d7e2e
- id: contracts
  resource: ../../../tests/test_ci_workflow.py
  revision: 1bf6a599bd0328f96491e6b507bdb1cbc828376b
  working_tree: modified
  sha256: c28ea59bb48c074d513b2f72fd0b2e5338e5b9551606fabd8f1c8fc7b86a20f3
- id: renovate
  resource: ../../../renovate.json
  revision: 1705035bcadfc247a80702862ed98f01fdb9024c
  working_tree: modified
  sha256: 58b33d337cf9fb63b8b65719f98b32c5c50623a59f1744a808cf349e6caa75f3
- id: rules
  resource: ../../../infra/github/Pulumi.yaml
  revision: ddd80e12837632f49b7df2640b64535e33ef16db
  working_tree: modified
  sha256: c45f2337c5d61a266203a500654460fb59cba2c86f90bc1299993d94b9a7f458
---

# Stable pin and minimum supported version

Development, ordinary CI, and wheel builds use the concrete stable version in `rust-toolchain.toml`. Keep the minimum supported Rust version in `Cargo.toml` equal to that pin. Source builds require that version or later; compatible prebuilt wheels do not require Rust to be installed.[^development][^pin][^manifest]

Workflow contract tests check equality of the pin and minimum version. The dedicated older-compiler MSRV job was removed; quality checks and tests use the pinned version. A latest-version canary remains to identify fixes needed for the next update.[^contracts][^ci][^development]

# Update procedure

Check the official release list and update the pin and minimum version in the same PR. Renovate's rust-toolchain manager detects pin updates, but do not assume it also updates Cargo's minimum version; the maintainer must align them. Ordinary updates use Renovate's three-day post-release waiting period.[^development][^renovate]

Run formatting, Clippy, all workspace tests, contract-enabled tests, and Python quality checks. Use the release workflow's PR preview for each OS's wheel build and smoke tests, and run non-Linux CI once against the final ref. The development guide is canonical for exact commands.[^development]

# Nightly and required checks

Fuzzing and randomized test order use nightly-2026-12-27. Confirm nightly builds when updating stable. When changing the nightly date, align CI, scheduled fuzzing, execution scripts, cache keys, contract tests, and documented command examples; run fuzzing and randomized tests.[^development][^ci][^fuzz]

The historical `infra/github/Pulumi.yaml` required-check configuration targets `tokyogas-tech/hoimin`, not `HayaoSuzuki/hoimin`. It is outside current work following the transfer. When interpreting that configuration, check its repository and workflow scope and consult the operational procedure linked from the development guide.[^rules]

# Verification scope

The current stable pin and minimum source-build version are Rust 1.101.0.
The 1.100.0 update adapted optional collection defaults and annotation-transfer
eligibility expressions to its Clippy checks. Historical measurement records
retain the compiler versions used for those measurements.

This page records the update policy adopted in Issue #739. It does not guarantee execution success for a particular Rust version or OS. Record results and unverified conditions in each update PR. Retain historical MSRV designs as past decisions; use this page and the development guide for current procedures.

[^development]: [development.md](../guides/contributing.md).
[^pin]: [rust-toolchain.toml](../../../rust-toolchain.toml).
[^manifest]: [Cargo.toml](../../../Cargo.toml).
[^ci]: [ci.yml](../../../.github/workflows/ci.yml).
[^fuzz]: [ci_fuzz.py](../../../tools/ci_fuzz.py).
[^contracts]: [test_ci_workflow.py](../../../tests/test_ci_workflow.py).
[^renovate]: [renovate.json](../../../renovate.json).
[^rules]: [Pulumi.yaml](../../../infra/github/Pulumi.yaml).
