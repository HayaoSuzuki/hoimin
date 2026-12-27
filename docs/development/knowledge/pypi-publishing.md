---
type: Playbook
title: Publishing wheels to PyPI
description: Automatic publication via TestPyPI, Trusted Publishers, original build attestations and recovery.
status: draft
catalog_revision: 36aa4cd696f4db28cd4811a0995d85df89b56eb5
sources:
- id: wheel-policy
  resource: ../../../tools/release_policy.py
  revision: 84606ff1cc92977d116d81fa6b5dc32eea269c90
  working_tree: clean
  sha256: e382936a4529f5d6cccf8cf6f6cc51b2028b302e2b212ba0b3f97039143eca7e
- id: release-source
  resource: ../../../tools/pypi_release_source.py
  revision: 84606ff1cc92977d116d81fa6b5dc32eea269c90
  working_tree: clean
  sha256: 7f315a77f0be1e0dae8077aaa9fd9d7b3e36987f5444f30acd2142389a2aa832
- id: admission-tests
  resource: ../../../tests/test_release_admission_oracle.py
  revision: 84606ff1cc92977d116d81fa6b5dc32eea269c90
  working_tree: clean
  sha256: cd11c7e0fee5d803e875a63c5a7d44bf72524879757c69ea8c7db7fb7893bc1c
- id: guide
  resource: ../releases/pypi-publishing.md
  revision: a12efd11558b43962febb0f79cd668681475d450
  working_tree: modified
  sha256: cf432d57c4c54c2fe4491b4378873149d4bdd34e57e0ce3e280125d55ae1d3e1
- id: validator
  resource: ../../../tools/pypi_release.py
  revision: 84606ff1cc92977d116d81fa6b5dc32eea269c90
  working_tree: clean
  sha256: 5759820fdf34c10a0a2996d5bb55481cc828ec7ed57dee953759de7244a92ad2
- id: tests
  resource: ../../../tests/test_pypi_release.py
  working_tree: modified
  sha256: 16e2e267eeeab4738108301763f0c3e197aaaa90b600f12d5f91dbdb31cd0507
  revision: 52e12a30bf40cb8b0040e21e776c8b75bc37ccc6
- id: wheel-smoke
  resource: ../../../tests/wheel_smoke.py
  revision: e0009c4ff3392f6c47a98a06722151fc76302941
  working_tree: modified
  sha256: d7cea7105dc65b3b9d5938a1e2fd9f68d902b97b43038a9d56ac4e2218f4a6de
- id: wheel-smoke-tests
  resource: ../../../tests/test_wheel_smoke.py
  revision: e0009c4ff3392f6c47a98a06722151fc76302941
  working_tree: modified
  sha256: be6d7640de77a9a8108c4219cfcaa0766ca5c3df3b2407ad936836f26d51a027
- id: release-workflow
  resource: ../../../.github/workflows/release.yml
  revision: a12efd11558b43962febb0f79cd668681475d450
  working_tree: modified
  sha256: 0acf647bbd81833f49373b331589e6da0344c15cd3a00f497ec012f4050cd77e
- id: ci-tests
  resource: ../../../tests/test_ci_workflow.py
  revision: a12efd11558b43962febb0f79cd668681475d450
  working_tree: modified
  sha256: 85126beb1d1081c095732be2287bf865e543dd9c1b66154b301fd371dedec0a4
- id: provenance
  resource: ../../../tools/pypi_provenance.py
  revision: 84606ff1cc92977d116d81fa6b5dc32eea269c90
  working_tree: clean
  sha256: dd404ba773b1eea1ea6ec1ec5ad8da011b96f6672a0bda012c2f743f2aebba71
- id: provenance-tests
  resource: ../../../tests/test_pypi_provenance.py
  revision: 84606ff1cc92977d116d81fa6b5dc32eea269c90
  working_tree: clean
  sha256: c7e99bf2cb1f45148694df206ddc0ed7fcd096ed04fc94c44ceceac355380fcb
- id: review
  resource: ../work/reviews/2026-10-10-issue-771-pypi-provenance.md
  revision: 52e12a30bf40cb8b0040e21e776c8b75bc37ccc6
  working_tree: modified
  sha256: a35194bb515f91d4aeb1d0f1176b729cca04ab4ff55de1864820e5e7f127c499
- id: bootstrap
  resource: ../work/reviews/2026-10-11-issue-771-hosted-verification.md
  revision: 3dbf6dfdb107cb83c1834fa8d3bf057e95243326
  working_tree: modified
  sha256: e42ecdafe5fb25831f6652d8ba97d6517571b7ef0a0dbaf9c19f6a7b42b77263
- id: bootstrap-evidence
  resource: ../work/reviews/2026-10-11-issue-771-hosted-verification.json
  revision: 3dbf6dfdb107cb83c1834fa8d3bf057e95243326
  working_tree: untracked
  sha256: 3d2f452405473746b7dfe837c8ed00f21453e05fc3dc3476565b3d1a19b37883
- id: ci
  resource: ../../../.github/workflows/ci.yml
  revision: a12efd11558b43962febb0f79cd668681475d450
  working_tree: modified
  sha256: 619efce2a36b79d97800145a640752528ab08c0b3cb6005acb94559699a3e168
---

# Publication scope and procedure

CI runs before merge. The release workflow confirms the `main` push SHA belongs
to a merged PR before publishing a GitHub Release at that SHA.[^release-workflow] With `PYPI_AUTO_PUBLISH=true`,
successful GitHub publication dispatches a publication-only `release.yml` run.
The same wheels reach PyPI only after TestPyPI publication and verification of
all three wheels and both attestations. The [publication guide](../releases/pypi-publishing.md)
is canonical for registration values and commands.[^guide][^ci]

PR previews and stable builds require one `py3-none` wheel per platform
before installing the assembled files. Both Linux platform tags must appear
exactly once on the same wheel. Their order may vary across builds. The
Lean-generated cases check the preview and stable inventories against the
Python assembly and preparation paths.[^wheel-policy][^admission-tests]

The first GitHub asset listing fixes the exact wheel names for that run.
The second listing must preserve the names and IDs. The manifest, build
attestations and upload directory must all use those names. A reordered
name during recovery fails verification.[^release-source][^validator][^provenance][^provenance-tests]

Preparation checks tag membership in main, published GitHub Release status, and all three wheel names, hashes, metadata, and license text. Only validated wheels reach publication jobs, which neither check out source nor build it. At the index-publication stage, only the TestPyPI and PyPI upload jobs receive `id-token: write`.[^release-workflow][^validator]

# Account configuration

Register a Trusted Publisher on both PyPI and TestPyPI with owner `HayaoSuzuki`, repository `hoimin`, and workflow `release.yml`. Use environment `pypi` or `testpypi` to match the destination. Both GitHub environments need main-only branch restrictions; adding the workflow alone does not configure them.[^guide]

Required environment reviewers make publication wait for approval. For fully automatic publication, retain main-only restrictions while allowing publication without reviewers. Enable the automatic-publication variable after registration and initial hosted verification.[^guide]

# Validation scope and recheck conditions

GitHub Release PR preview is selected for distribution-input changes and always for manual runs without a tag. Publication-only manual runs skip builds.
Preview preparation uses read permissions; only post-merge tag reservation and publication use write permissions.[^release-workflow]

GitHub Release builds use event `github.sha` for PR and manual validation and
the original `main` push SHA for post-merge publication. The release compares
that push SHA against the associated PR's `merge_commit_sha` before reserving
a tag. The checked-out commit must equal the event source in the build
attestation.[^ci][^release-workflow][^ci-tests]

Post-build wheel smoke tests check `Elastic-2.0` and the transferred repository's Repository, Issues, and Changelog URLs before isolated installation and CLI execution. Metadata regressions reject the former `MIT` license and former organization's URLs. Update these expectations when changing the license or public URLs.[^wheel-smoke][^wheel-smoke-tests]

The installed CLI smoke uses default JSONL output without `--format`. It requires
initial/final run events, a successful complete summary and at least one
conclusive mutant outcome; it rejects retired aggregate output and incomplete
streams. The archive smoke shares this execution helper.[^wheel-smoke][^wheel-smoke-tests]

License-text comparison tolerates only CRLF/LF differences from Windows checkout. Text or whitespace changes are rejected; wheel bytes and SHA-256 verification remain unchanged.[^validator][^tests]

Local tests validate rejection of missing/corrupt wheels, wrong versions or licenses, duplicate metadata, and invalid tags. Actual OIDC authentication, environment approval, and index uploads are outside local validation and require initial TestPyPI publication checks.[^tests][^guide]

After workflow or validator fixes, start a new manual run after merging to main. GitHub Re-run uses the original commit and does not incorporate code fixes.[^guide]

Reuse a validated publication without reuploading only when all three existing files and both attestations pass validation. Do not use unconditional `skip-existing`. For partial uploads, inspect registered files and hashes and publish a new version if needed. Recheck registration and validation when changing the workflow name, owner, environments, Python support, wheel platform names, or license text.[^guide][^validator]

[^guide]: [PyPI publication guide](../releases/pypi-publishing.md).
[^validator]: [Artifact validation](../../../tools/pypi_release.py).
[^tests]: [Publication preparation regressions](../../../tests/test_pypi_release.py).
[^wheel-smoke]: [Wheel smoke tests](../../../tests/wheel_smoke.py).
[^wheel-smoke-tests]: [Wheel validation regressions](../../../tests/test_wheel_smoke.py).
[^release-workflow]: [GitHub Release build and publication workflow](../../../.github/workflows/release.yml).
[^ci]: [Reusable CI workflow](../../../.github/workflows/ci.yml).
[^ci-tests]: [CI workflow regressions](../../../tests/test_ci_workflow.py).

# Build attestations and publication events

Generate each wheel's SLSA attestation at build time and convert it to PEP 740 without changing the original signed statement.
PyPI validates both attestations against the uploading Trusted Publisher. The
build uses `release.yml` as the top-level workflow so the certificate's Build
Config URI identifies the expected workflow. The upload jobs execute directly
in a separate `release.yml` run with their registered environments.[^provenance][^review]

After successful GitHub publication, a restricted job uses `actions: write`
to dispatch `release.yml` directly on `main` for the registered Trusted Publisher.
The publication-only run checks the original tag, source, workflow, and wheel digest.
Do not confuse the publication certificate's source revision with the build revision.[^release-workflow][^provenance]

Distinguish recorded real-signature rejection tests from control-flow tests with substituted external services.
On 2026-10-11 (JST), main with the format fix published v0.3.6 to TestPyPI and PyPI, then retrieved and verified all three wheels from each index.
SHA-256 values matched GitHub Release, and SLSA and Publish signature verification succeeded.
The build source was `c9f92eb`, the publication run used `3dbf6df`, and the original build statement was preserved byte for byte.[^bootstrap][^bootstrap-evidence]

After confirming rejection of five cases (altered bytes, wrong repository, wrong source, wrong workflow, and corrupt signature), `PYPI_AUTO_PUBLISH=true` was set and read back.
The initial failure, recovery, run IDs, and publication-certificate attributes are recorded in the hosted report and JSON.[^provenance-tests][^bootstrap][^bootstrap-evidence]

v0.3.7 also passed publication and retrieval verification on both indexes. PyPI's version API returned 404 immediately after publication, so only the failed verification job was rerun after propagation. This historical recovery used a manual rerun.[^bootstrap]

[^wheel-policy]: [Wheel platform requirements](../../../tools/release_policy.py).
[^release-source]: [GitHub release snapshots and download](../../../tools/pypi_release_source.py).
[^admission-tests]: [Replay of the generated release inventories](../../../tests/test_release_admission_oracle.py).
[^provenance]: [Attestation conversion and post-publication validation](../../../tools/pypi_provenance.py).
[^provenance-tests]: [Attestation and publication-gate regressions](../../../tests/test_pypi_provenance.py).
[^review]: [Issue #771 design and verification record](../work/reviews/2026-10-10-issue-771-pypi-provenance.md).
[^bootstrap]: [Issue #771 hosted bootstrap record](../work/reviews/2026-10-11-issue-771-hosted-verification.md).
[^bootstrap-evidence]: [Both indexes' verification JSON](../work/reviews/2026-10-11-issue-771-hosted-verification.json).

## Waiting for post-publication 404s

Only post-publication verification retries HTTP 404, using exponential delays of 10, 20, and 40 seconds, then at most 60 seconds, with at most 61 attempts and a 600-second monotonic budget.
Network and verification time count toward that budget; no new verification starts if the deadline has been reached after sleeping.
An in-flight verification can finish after the deadline, so the entire job, including dependency setup, also has a 15-minute limit.
Wait logs identify the index, version, and remaining budget. This does not relax inspect's absence decision, non-404 errors, byte checks, or signature rejection conditions.[^guide][^provenance][^provenance-tests][^release-workflow]
