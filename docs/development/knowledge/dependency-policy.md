---
type: Contract
title: Dependency licenses, sources and update constraints
description: Rust license/source policies, build-script review and development update constraints.
status: draft
catalog_revision: 79b6bde29b05e9904c8efff59e02d0c45377d7f7
sources:
- id: update-rules
  resource: ../../../renovate.json
  revision: 581654c2dc676986b2d28ff7c46b8db6082d7338
  working_tree: clean
  sha256: 58b33d337cf9fb63b8b65719f98b32c5c50623a59f1744a808cf349e6caa75f3
- id: python-requirements
  resource: ../../../pyproject.toml
  revision: e4eab04be6f5fecc7fa13f3ed51e55c6a98eed2b
  working_tree: modified
  sha256: 8a5e554608622ce9d27524fb7a078b11fca18450b89cd3b891fa5e992ad2348b
- id: inventory
  resource: ../dependencies/build-scripts.md
  revision: ebcf3a675864371d28de8a9f28492390cc2107f9
  working_tree: modified
  sha256: bfca3eed3ccee236e08c566682506719373191f688f1d8711e3cff06db729e2f
- id: policy
  resource: ../dependencies/policy.md
  revision: 8ba542d93e8f7575b5b0421f7536991e5ba8ab64
  working_tree: modified
  sha256: b2f05966e110f983d83390826ab7c0eb268f7f7503cfb800bb0fa1cbb4567612
- id: config
  resource: ../../../deny.toml
  revision: b6681f6e4d5ff9a3d7408172e99d3fe4264a40e2
  working_tree: clean
  sha256: 91ae7d4bd05eb224ab7df7880a82862172c48d666101f1354e67646f79fb929e
- id: workflow
  resource: ../../../.github/workflows/dependency-audit.yml
  revision: bb7a738f812e362387a6253b960d80b1797f91fa
  working_tree: clean
  sha256: 01a0570da10f6738567bb902d7c7b65615c2d960712af296c38e27c16594c94b
- id: development
  resource: ../guides/contributing.md
  revision: e4eab04be6f5fecc7fa13f3ed51e55c6a98eed2b
  working_tree: modified
  sha256: 0ee8b7ad52e17d3f7eefdb60a13fa101cfd7a0d5aff1c9687157702ba9f71365
---

# Check scope

Check the main and fuzz workspaces with fixed lockfiles, all features, and no target filtering.
This includes normal, build, development, and other-OS dependencies; it does not mean every crate is included in every distribution.[^policy][^workflow]

# Allowances and exceptions

Reject unapproved licenses and unknown registry/git sources.
Limit ELv2 to `hoimin-core`, `hoimin-python` and
`hoimin-cli` versions `>=0.17.0, <0.18.0`,
plus the `hoimin-fuzz` 0.0.0 harness. NCSA remains limited to libfuzzer-sys 0.4.13.
Review local paths through repository diffs; passing automated checks does not establish safety or fulfillment of license obligations.[^policy][^config]

# Build-script changes

Regenerate the custom-build target inventory with dependency updates and review additions, removals, and version changes.
The initial approach uses manual diff review, without a custom analyzer or a build-script rejection gate.
It does not guarantee the safety of proc macros or script contents.[^policy]

Recheck the inventory and narrow exceptions when dependencies, features, toolchains, or hoimin's minor version change.
Maintain vulnerability audits and SBOMs as separate checks and evidence.[^policy][^workflow]

[^policy]: [Dependency policy](../dependencies/policy.md).
[^config]: [Allowlist configuration](../../../deny.toml).
[^workflow]: [Dependency audit workflow](../../../.github/workflows/dependency-audit.yml).

The optional Rust `contracts` feature uses repository macros without an external
contract crate or MPL-2.0 exception. Dated adoption reviews describe the former
dependency. See [release version checks and Rust contracts](typed-results-and-contracts.md).[^policy][^config]

# Development update constraints

CI Python updates follow the supported 3.14 and 3.15 minor series. Review the
Renovate `actions/python-versions` rule alongside package support when changing
that range.[^update-rules][^python-requirements]

Python requirements such as `hypothesis>=6.170.1,<7` permit minor and patch
updates within the current major version. The 0.x ranges for `tomlkit`,
`pypi-attestations`, `hypothesmith`, and `shellcheck-py` permit minor updates
below 1.0. Hypothesis uses matching ranges in the `dev` and `fuzz` groups;
`uv.lock` records the selected versions. See the [development guide](../guides/contributing.md#dependency-vulnerability-audits)
for updating all groups.[^python-requirements][^development]

General Rust 0.x dependencies use explicit `<1` upper bounds to permit minor
updates. The vendored Ruff parser and its exactly pinned companion crates share
an upstream release to preserve AST type identity. The
[dependency update procedure](../dependencies/policy.md#dependency-updates) covers
all three Cargo workspaces and the source-review conditions for license exceptions.
[^policy]

Renovate applies a three-day minimum release age to routine updates for both
production and development dependencies. Apply the same wait to manual
updates. Security fixes can bypass it.[^policy] Renovate groups routine updates in the
Monday 00:00–06:00 window in Japan time.
Standalone lockfile maintenance uses that window on the first Monday of each
month. GitHub vulnerability alerts can open separate PRs at any time.
The Cargo and Python managers use `update-lockfile`. Committed lockfiles
determine the versions used by frozen Python syncs and locked Cargo builds.
Version ranges define the versions available to
future updates. Dependency audits remain separate checks.[^update-rules][^policy][^development]

The vendored parser, its companion crates and release SBOMs share a Ruff
version. Check the main, fuzz and Quint Connect lockfiles together when
updating Ruff.[^policy]

The [Quint Connect workspace](../dependencies/policy.md#itf-in-quint-connect)
uses a local ITF reader for both dependency paths. Its optional Serde field
adapters stay disabled so that the verification lockfile excludes
`serde_with` and `chrono`. Recheck both paths when updating `itf` or
`quint-connect`.[^policy]

The December 26 inventory records 158 main-workspace packages and 76 fuzz
packages from locked, all-feature metadata. The main workspace has 34 packages
with build scripts and the fuzz workspace has 20. Limiting the features of
`uuid` and `proptest` removes the `wasm-bindgen`, `wasm-bindgen-shared`
and `borsh` build scripts from the main workspace. Omitting heap size
estimates in the parser removes the `get-size2` build script from both
workspaces.[^inventory]

[^update-rules]: [Renovate rules](../../../renovate.json).
[^python-requirements]: [Python package and development requirements](../../../pyproject.toml).
[^inventory]: [Build script inventory](../dependencies/build-scripts.md).
[^development]: [Development guide](../guides/contributing.md).
