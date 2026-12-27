---
type: Contract
title: GitHub Release build provenance
description: Artifact/attestation identity, source identity, publication gates and
  hosted evidence.
status: draft
sources:
- id: tooling
  resource: ../../../pyproject.toml
  revision: e4eab04be6f5fecc7fa13f3ed51e55c6a98eed2b
  working_tree: modified
  sha256: 8a5e554608622ce9d27524fb7a078b11fca18450b89cd3b891fa5e992ad2348b
- id: maintenance-policy
  resource: ../../../tools/release_maintenance.py
  revision: 84606ff1cc92977d116d81fa6b5dc32eea269c90
  working_tree: clean
  sha256: 9a923834e3e56891ebdc1c7d6557bdf9b2ad50832d5dd537c6c3841ed9e63ffb
- id: workflow
  resource: ../../../.github/workflows/release.yml
  revision: a12efd11558b43962febb0f79cd668681475d450
  working_tree: modified
  sha256: 0acf647bbd81833f49373b331589e6da0344c15cd3a00f497ec012f4050cd77e
- id: validator
  resource: ../../../tools/release.py
  revision: e4eab04be6f5fecc7fa13f3ed51e55c6a98eed2b
  working_tree: modified
  sha256: 727eb81f2ccf684f1c4c06ed2b53436227cce4e7c10738bd1754e2c0d4a384a5
- id: guide
  resource: ../releases/index.md
  revision: a12efd11558b43962febb0f79cd668681475d450
  working_tree: modified
  sha256: 98fc79ac007503947eb0cf933c5518c35a9c3c09176202b85cb51142f9e6c175
- id: review
  resource: ../work/reviews/2026-10-10-issue-750-release-provenance.md
  revision: c08574663a363228fed310fbf75157831b4a5669
  working_tree: modified
  sha256: 70e05665ae643e033fadb37a5499b175cf5e8ddce881192b13fc783e3a4f809f
- id: hosted
  resource: ../work/reviews/2026-10-10-issue-750-hosted-verification.json
  revision: c08574663a363228fed310fbf75157831b4a5669
  working_tree: untracked
  sha256: ae58498410a4d1d5ce6918244e4af5b78667d82daba568e5c3502ed4943a9c8f
- id: ci
  resource: ../../../.github/workflows/ci.yml
  revision: a12efd11558b43962febb0f79cd668681475d450
  working_tree: modified
  sha256: 619efce2a36b79d97800145a640752528ab08c0b3cb6005acb94559699a3e168
---

# Attested files and publication gates

GitHub Release provenance covers 13 files: three archives, three wheels, six SBOMs, and one SHA256SUMS file.
Attestation and publication jobs download the same immutable verified artifact by the ID emitted by validation.
Both jobs revalidate the complete inventory, artifact digests and commits in SBOMs, and checksum-list bytes without repairing or regenerating inputs.[^workflow][^validator]

Preview assembly, stable signing, PyPI preparation and the seven-day retention
check share the [wheel inventory policy](pypi-publishing.md). Signing uses
the original filenames from the verified manifest. Two Linux wheels with
the same platform tags in different orders block signing and archive
cleanup.[^validator][^maintenance-policy]

The attestation job pins the official Action by full SHA and uses only contents read, id-token write, and attestations write permissions.
PRs and manual previews do not sign or register attestations.
Before allowing publication, verify every file with the generated bundle and check rejection of altered bytes, another repository, and a different source SHA.
Validation or evidence-storage failures stop publication; protection against modifying already published Releases remains in place.[^workflow]

For PyPI, the same build job also registers a single-subject attestation for each wheel. Preserve the 13-file GitHub Release inventory and do not create new build attestations at publication time. See [PyPI wheel publication](pypi-publishing.md) for TestPyPI-to-PyPI gates and configuration.[^workflow]

# Source and workflow identity

Require the prepared commit, checkout HEAD, and event source SHA to match.
CI runs before merge. On a push to `main`, the read-only eligibility job
in `release.yml` matches that SHA to an exact PR merge commit. Any selected
delegated cgroup test must pass before tag reservation. Signing requires `release.yml` to be the top-level
workflow so its Build Config URI matches the PyPI Trusted Publisher. GitHub
attestation verification also identifies `release.yml` as the signer.[^ci][^workflow]
Source SHA and workflow SHA have different meanings; compare them separately using `--source-digest` and `--signer-digest`.
Also constrain the workflow path and repository to the consumer's expected values.
Do not assume a checkout operation changes OIDC source identity.[^workflow][^guide]

Retain the existing build-time adjustment of manifests and lockfiles to the reserved version.
The attestation identifies the workflow and source including that adjustment; it does not guarantee an unchanged working tree, reproducible builds, absence of vulnerabilities, or OS code signing.[^guide]

# Verification evidence and rechecking

Only the three platform uploads and their combined verified archive are
eligible for post-publication cleanup. The job checks publication age,
inventory metadata, tag identity and the successful push run. Its decision
does not confer trust on an asset. Public assets and attestations remain
available for independent verification. Diagnostic evidence keeps its
ordinary Actions expiry. A preview archive expires seven days from upload.
See [retention and recovery](../releases/index.md#release-retention-and-recovery).[^maintenance-policy]

The [verification record](../work/reviews/2026-10-10-issue-750-release-provenance.md) records local regressions, shell control flow, strict lint, mutation checks, and at least five self-reviews at each stage.
Local tests are not treated as issuing GitHub OIDC certificates.[^review]

Post-merge run `38052986762` published v0.3.4 and checked certificate source/workflow identity, signatures for all 13 files, four rejection cases, byte identity between published files and verified-release, and SBOM digests.
Both source and workflow SHA for that measurement were `c08574663a363228fed310fbf75157831b4a5669`.
Certificate attributes and digests are stored in the [hosted evidence JSON](../work/reviews/2026-10-10-issue-750-hosted-verification.json).[^hosted]
Recheck when changing triggers, permissions, official Actions, GH CLI, artifact retrieval, or the distribution inventory.[^guide][^review]

[^workflow]: [Release workflow](../../../.github/workflows/release.yml).
[^maintenance-policy]: The selection rules are in `tools/release_maintenance.py`.
[^ci]: [Reusable CI workflow](../../../.github/workflows/ci.yml).
[^validator]: [Checksum and SBOM validation](../../../tools/release.py).
[^guide]: [Consumer verification and reruns](../releases/index.md#github-build-provenance).
[^review]: [Issue #750 verification record](../work/reviews/2026-10-10-issue-750-release-provenance.md).
[^hosted]: [v0.3.4 certificate attributes, published digests and rejection results](../work/reviews/2026-10-10-issue-750-hosted-verification.json).

Release jobs install the locked `internal-tooling` group before importing
the release helpers. The group provides `tomlkit` for editing version files.
See [release version checks](typed-results-and-contracts.md).[^validator][^workflow][^tooling]

[^tooling]: [Python dependency groups](../../../pyproject.toml).
