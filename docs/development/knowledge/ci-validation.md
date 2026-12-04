---
type: Contract
title: CI selection and required checks
description: Conservative diff classification, result aggregation and workflow validation.
status: draft
catalog_revision: 00893465e0328204453e5008dc3884035b85c7bd
sources:
- id: guide
  resource: ../ci/index.md
  revision: b8e839798f0d644171433215b52eb612f884bc09
  working_tree: modified
  sha256: 0ab7a8337951a7b461c44162b7b104daaa6ab0d3375d69ee27b51ae5cf07926e
- id: planner
  resource: ../../../tools/ci_selection.py
  revision: c08fef10e847f1ee2d0354776d1706f36e3af85c
  working_tree: modified
  sha256: a2b7371601d078fd19b543f6acb5b3514f54392643fcc6784524518082cd4ff5
- id: ci
  resource: ../../../.github/workflows/ci.yml
  revision: b8e839798f0d644171433215b52eb612f884bc09
  working_tree: modified
  sha256: d720035fc74cf7cfd529b42da1cf1d0ab2901faeb3d59d1818b4007891cd4ac0
- id: release
  resource: ../../../.github/workflows/release.yml
  revision: b8e839798f0d644171433215b52eb612f884bc09
  working_tree: modified
  sha256: d57c5d8c491c39928713f27832386aad219713d16bc666333e7f765c1cff15f1
- id: non-linux-ci
  resource: ../../../.github/workflows/non-linux-ci.yml
  revision: c9f17e694863aa512312bb570a61b9297073dc52
  working_tree: clean
  sha256: afe7874e2eb184a81898860bf3d29994daf8adc7f10fea0b612945c9aca40d95
---

# Selection and aggregation contracts

Unknown diffs select all checks.
Documentation changes still run change selection, quality/workflow checks, and aggregation.
Aggregation requires success for required jobs and rejects failure, cancellation, skipping, or missing results.
Only intentional skips of unselected conditional jobs are accepted.[^planner][^ci]

Changes to generated `docs/user/reference/cli.md` select Rust validation even when documentation is the only change.
The Rust job runs the generator with `--check` to reject differences between CLI definitions and generated documentation.
See [CLI reference generation and synchronization](cli-reference.md) for scope and regeneration.[^planner][^ci]

Changes to the Quint verification drivers select Python, Rust, formal, and
distribution checks.
Changes to production budget arithmetic and Creusot specifications continue to
select the Creusot proof job, including when a change also touches a Quint
driver.[^planner][^ci]

# Publication and checking operations

Only superseded PR validation and preview runs are cancelled.
Preview is selected for distribution-input changes and manual runs.
On a `main` push, the release workflow runs CI from the same commit using read
permissions. Successful CI precedes a read-only merged PR lookup in the
canonical repository. Tag reservation has its own write permission.
Publication is gated by release asset validation and attestation.[^ci][^release]
Provenance jobs with write permissions are also limited to post-merge execution, and publication requires successful attestation and verification.
See [release provenance](release-provenance.md) for scope and hosted validation.
Jobs with write permissions do not execute PR head code.[^release]

Attestation requires successful independent archive execution, Linux-wheel execution on glibc 2.17, and ABI recording.
See [artifact execution checks](artifact-smoke.md) for details and limitations.[^release]

After successful GitHub Release publication, an optional enablement variable starts a separate `workflow_dispatch` run for PyPI publication. Production publication requires successful TestPyPI retrieval and verification. Leave the variable unset before registration; see [PyPI wheel publication](pypi-publishing.md).[^release]

All workflows are checked with actionlint, ShellCheck, and zizmor at the exact
versions recorded in `uv.lock`. Their manifest ranges permit minor and patch
updates; see [dependency update constraints](dependency-policy.md#development-update-constraints).
Do not apply severity cutoffs or blanket ShellCheck exclusions; document necessary exceptions inline with reasons.
The operational guide is canonical for local commands, exceptions, measurements, and tool limitations.[^guide]

# Unverified conditions and rechecking

The initial Linux cargo-nextest evaluation confirmed matching test lists and successful execution, but found no speedup with two workers, so cargo test was retained.
See the [evaluation results](../performance/nextest/2026-10-11-linux.md) for runtime capability skips versus ignored tests, measurement conditions, resource usage, and reevaluation scope.[^guide]

Hosted checks confirmed full-validation CI and three-platform preview success/timing, and cancellation of old CI on PR repush.
Those measurements cover PRs changing workflows and distribution inputs; documentation-only reduction rates and merge queue execution remain unverified.[^guide]
Required checks at the transferred repository were not configured at the recorded inspection; use `CI result` when enabling them.
The former organization's configuration is outside scope.
Recheck this contract and negative tests when changing path classification, job names, publication events, runners, or lint versions.[^guide]

[^guide]: [CI operational guide](../ci/index.md).
[^planner]: [Change selection and aggregation](../../../tools/ci_selection.py).
[^ci]: [CI workflow](../../../.github/workflows/ci.yml).
[^release]: [Release workflow](../../../.github/workflows/release.yml).


# Production arithmetic proof gate

`CI result` requires success from the selected `creusot` job. It checks effective
pinned tools and configuration, regenerates current-source obligations and proves
all three release targets using no-cache strategy replay. Its 30-minute budget
includes image setup; tool-image caching cannot substitute for a new proof.
Missing or stale source contracts/goals and final unproved goals fail the job.
See the [proof contract and evidence](creusot-budget-proofs.md).[^ci]

# Python runtime coverage

Linux Rust validation and manual Windows/macOS Rust validation run with Python 3.14 and 3.15. Each Rust matrix job sets `UV_PYTHON` to its selected version so the syntax compiler oracle uses the intended interpreter.[^non-linux-python]
Performance artifact names include the Python version so matrix jobs cannot overwrite one another.
Change selection, aggregation and quality tooling retain Python 3.14 as their common baseline.[^guide][^ci]

Development and release wheel jobs exercise the same wheel on both versions.
Both release smoke steps must succeed before the platform artifacts can reach validation and publication.
These workflow conditions describe required checks; successful local Windows execution does not establish successful hosted Linux/macOS execution.[^guide][^release]

[^non-linux-python]: [Manual non-Linux Rust matrix](../../../.github/workflows/non-linux-ci.yml).
