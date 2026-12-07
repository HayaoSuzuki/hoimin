---
type: Contract
title: Dependency licenses, sources and update constraints
description: Rust license/source policies, build-script review and development update constraints.
status: draft
catalog_revision: 79b6bde29b05e9904c8efff59e02d0c45377d7f7
sources:
- id: update-rules
  resource: ../../../renovate.json
  revision: 1705035bcadfc247a80702862ed98f01fdb9024c
  working_tree: modified
  sha256: 58b33d337cf9fb63b8b65719f98b32c5c50623a59f1744a808cf349e6caa75f3
- id: python-requirements
  resource: ../../../pyproject.toml
  revision: 4b8be796f12f6b252e0e82acc9c33410d7d7515c
  working_tree: clean
  sha256: 109eef5f64d1bb7382556b277162e1d8931407ac91d3070daf2a1e350783bccc
- id: inventory
  resource: ../dependencies/build-scripts.md
  revision: 1705035bcadfc247a80702862ed98f01fdb9024c
  working_tree: modified
  sha256: fdf5481fe82d753e8760a75b5ddef85c8f33152296aef8de703ae7ad34496137
- id: policy
  resource: ../dependencies/policy.md
  revision: 62dce78380a24c79b9e13d90ac9b72ec42bb7a0b
  working_tree: modified
  sha256: 89ef73aa88321050c397688cb297d7b8de090bec713a5514ef0305126000cac5
- id: config
  resource: ../../../deny.toml
  revision: 62dce78380a24c79b9e13d90ac9b72ec42bb7a0b
  working_tree: modified
  sha256: 2760ce59a174f361a9f407ec887e38265fb7bc3a1d265b43402fea3a916689b5
- id: workflow
  resource: ../../../.github/workflows/dependency-audit.yml
  revision: 1705035bcadfc247a80702862ed98f01fdb9024c
  working_tree: modified
  sha256: b311c462f78fe76c287729d370b499a41cd627fd6b334cd36c0c64c5d9e3c74f
- id: development
  resource: ../guides/contributing.md
  revision: 1705035bcadfc247a80702862ed98f01fdb9024c
  working_tree: modified
  sha256: 376b49621046f48e452dfaf7f6e87ca25a366bd39c515909286d81630e8fc4cb
---

# Check scope

Check the main and fuzz workspaces with fixed lockfiles, all features, and no target filtering.
This includes normal, build, development, and other-OS dependencies; it does not mean every crate is included in every distribution.[^policy][^workflow]

# Allowances and exceptions

Reject unapproved licenses and unknown registry/git sources.
Limit ELv2 to `hoimin-budget-math`, `hoimin-core`, `hoimin-python` and
`hoimin-cli` versions `>=0.16.0, <0.17.0`,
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
dependency. See [typed results and contracts](typed-results-and-contracts.md).[^policy][^config]

# Development update constraints

CI Python updates follow the supported 3.14 and 3.15 minor series. Review the
Renovate `actions/python-versions` rule alongside package support when changing
that range.[^update-rules][^python-requirements]

Python requirements such as `hypothesis>=6.170.1,<7` permit minor and patch
updates within the current major version. The 0.x ranges for `returns`,
`pypi-attestations`, `hypothesmith`, and `shellcheck-py` permit minor updates
below 1.0. Hypothesis uses matching ranges in the `dev` and `fuzz` groups;
`uv.lock` records the selected versions. See the [development guide](../guides/contributing.md#dependency-vulnerability-audits)
for updating all groups.[^python-requirements][^development]

General Rust 0.x dependencies use explicit `<1` upper bounds to permit minor
updates. The vendored Ruff parser and its exactly pinned companion crates share
an upstream release to preserve AST type identity. `creusot-std` is pinned to
the proof toolchain. The [dependency update procedure](../dependencies/policy.md#dependency-updates) covers
both Cargo workspaces and the source-review conditions for license exceptions.
[^policy]

Renovate applies a three-day minimum release age to routine updates for both
production and development dependencies. It groups routine updates in the
Monday 00:00–06:00 window in Japan time.
Standalone lockfile maintenance uses that window on the first Monday of each
month. GitHub vulnerability alerts can open separate PRs at any time.
The Cargo and Python managers use `update-lockfile`. Committed lockfiles
determine the versions used by frozen Python syncs and locked Cargo builds.
Version ranges define the versions available to
future updates. Dependency audits remain separate checks.[^update-rules][^policy][^development]

The December 7 inventory records 192 main-workspace packages and 108 fuzz packages
from locked, all-feature metadata. Its changed build-script list is review
input, not a certification of dependency code.[^inventory]

[^update-rules]: [Renovate rules](../../../renovate.json).
[^python-requirements]: [Python package and development requirements](../../../pyproject.toml).
[^inventory]: [Build script inventory](../dependencies/build-scripts.md).
[^development]: [Development guide](../guides/contributing.md).


# Verification-only dependencies

`creusot-std` and `creusot-std-proc` have exact 0.16.0 LGPL-2.1-or-later
exceptions. Normal target builds exclude their cfg-gated macros and libraries;
unfiltered lock audits include them. Upgrades require review of upstream source,
macro output, generated proof artifacts and notices. The
[licensing record](../../user/about/licensing.md#creusot-verification-dependencies) distinguishes
these facts from redistribution compliance. See the
[proof contract](creusot-budget-proofs.md).[^policy][^config]
