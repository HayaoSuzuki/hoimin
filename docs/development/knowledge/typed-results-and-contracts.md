---
type: Contract
title: Release version checks and Rust contracts
description: Expected release failures, optional budget checks, and verification limits.
status: draft
sources:
- id: release
  resource: ../../../tools/release.py
  revision: e4eab04be6f5fecc7fa13f3ed51e55c6a98eed2b
  working_tree: modified
  sha256: 727eb81f2ccf684f1c4c06ed2b53436227cce4e7c10738bd1754e2c0d4a384a5
- id: budget
  resource: ../../../crates/hoimin-core/src/budget.rs
  revision: 462f97b26749ea0caa3b83879c94bdd3cdce0f50
  working_tree: modified
  sha256: 395d904f50670b157a67c9511376e63fb2e34427cbf1eae07f7f47edceb19ad8
- id: policy
  resource: ../dependencies/policy.md
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: 27ce7c7cf99108c96b673c95cb45c5e3b9ad9b01d38eb9c32aec0d6531317d4d
- id: macros
  resource: ../../../crates/hoimin-core/src/contracts.rs
  revision: 462f97b26749ea0caa3b83879c94bdd3cdce0f50
  working_tree: clean
  sha256: 20934de885ef95edce36e1273f28fee58393fc230908e080c41c2014733a139a
- id: manifest
  resource: ../../../crates/hoimin-core/Cargo.toml
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: f13f0f6845526fd90160e523a794b12f4436af6d46d3408c2862072f1d05347a
- id: ci
  resource: ../../../.github/workflows/ci.yml
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: e27be52c4c425a306e44eb8946d82fd1a858811898841a46143c993feefa2fb8
---

# Expected failures and implementation defects

`validate_version` checks the syntax of stable and `-dev.N` versions without
converting digits to integers. `version_tuple` converts a stable version into
three integers for numeric tag ordering. Invalid syntax and integer conversion
failures raise `ValueError`. If the converted components fail to reproduce the
input, the explicit equality check raises `RuntimeError` even when Python runs
with optimizations enabled.[^release]

# Optional budget checks

The optional Rust `contracts` feature enables repository-owned standard-library
contract macros; its feature list is empty and it adds no external dependency.
Budget reserve/release check the invariant after successful and error results.
Reserve snapshots the old scalar total and checks that success adds the amount
and an error leaves the total unchanged. A closure contains fallible operations,
so its `?` returns reach the common checks. No ledger collection is cloned.
Disabled builds evaluate neither the snapshot nor contract conditions.
Unconditional validation and allocator uniqueness assertions remain active.
The repository's own CI continues to run contracts-feature tests.[^budget][^macros][^manifest][^ci]

# Adoption and evidence limits

The removed third-party macro's October 12 adoption review and preserved MPL
notice are historical evidence. Current contracts-feature builds use the same
repository macros as the other interior checks, with stable check IDs and debug
context. The original Python result wrappers and postcondition decorators
have also been removed.[^policy][^macros][^release]

These current Rust claims come from source inspection, not a fresh runtime test.
Runtime contracts and sampled properties are not formal proofs. This change adds
no new theorem or proof about Rust execution. See the historical [October 12 review record](
../work/reviews/2026-10-12-typed-results-and-contracts.md) for checks at its recorded
revision and the [maintainer guide](../guides/contributing.md#internal-python-results-and-rust-contracts)
for setup and activation.

[^release]: [Release helpers](../../../tools/release.py).
[^budget]: [Budget implementation](../../../crates/hoimin-core/src/budget.rs).
[^policy]: [Dependency policy](../dependencies/policy.md).

[^macros]: [Repository contract macros](../../../crates/hoimin-core/src/contracts.rs).
[^manifest]: [Core feature definition](../../../crates/hoimin-core/Cargo.toml).
[^ci]: [Rust CI](../../../.github/workflows/ci.yml).
