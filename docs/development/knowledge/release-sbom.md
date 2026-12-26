---
type: Contract
title: Release artifact SBOMs
description: Per-artifact Cargo dependency graphs, provenance and incomplete-release rejection.
status: draft
sources:
- id: ruff-parser-snapshot
  resource: ../../../vendor/ruff_python_parser/README.hoimin.md
  revision: ebcf3a675864371d28de8a9f28492390cc2107f9
  working_tree: modified
  sha256: 60ed8d211bb48aafadd769348d84fcadcccae20efd91f29a4676f5362b05c699
- id: ruff-parser-sbom
  resource: ../../../tools/sbom.py
  revision: ebcf3a675864371d28de8a9f28492390cc2107f9
  working_tree: modified
  sha256: c90634dec55dbc1e1b6a9349e175a0457241bc84438a4e307c53642b76cd0d7d
- id: current-macos-workflow
  resource: ../../../.github/workflows/release.yml
  revision: bb7a738f812e362387a6253b960d80b1797f91fa
  working_tree: clean
  sha256: 05bea3939ac90be9a6dc1e57ac691302b21d34ac3830c7b123d71120f05a768e
- id: current-macos-validator
  resource: ../../../tools/sbom.py
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: e37e593f32dc9625be8ae2565b90756f002eb86d88f64173efdf6374ddbd47dc
- id: issues-992-998-sdist-config
  resource: ../../../pyproject.toml
  revision: a8578a958702c8889dd8ad37ca813a09fe59b6a2
  working_tree: clean
  sha256: 5304c2030e5195b7310d9ba180bfb8140c2d1c090ec7d0b7d2e033b8a30723d5
- id: issues-992-998-sdist-archive
  resource: ../../../tests/test_sdist.py
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: 12d95811863b948d32373ea577a5b17dfa8d9d3299ba92588b2f4f45293a47e2
- id: issues-992-998-sbom-validator
  resource: ../../../tools/sbom.py
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: e37e593f32dc9625be8ae2565b90756f002eb86d88f64173efdf6374ddbd47dc
- id: issues-992-998-sbom-capture
  resource: ../../../tools/capture_sbom.py
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: 9f25f3734f44d77726501e634de1642bb5bb41bdec1892e41407b3d4ff28fdb3
- id: ci
  resource: ../ci/index.md
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: bff4d0a64ef121738aa23b6e4419ea34c906fe22bbe5dd9259dd9cb5b75b3bd4
- id: release
  resource: ../releases/index.md
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: 59d2623e9494c15b27e726d7a5f449741d61378d457a928b5663da3ed831ef7d
- id: design
  resource: ../work/designs/2026-10-10-issue-741-sbom-design.md
  working_tree: untracked
  sha256: 9025a3ca80f190d69b0df391bbb536df0304ad9948db1910420fab5bf7c4d6b9
- id: review
  resource: ../work/reports/2026-10-10-issue-741-sbom.md
  working_tree: modified
  sha256: 83c27615f328d8d1157cb8d138ed4520227bfab96cd5687a7bea9aebcafb3e1c
  revision: 1d2c0912d029318fd40c09f3e6576735c0a740e3
- id: python315-vendor
  resource: ../../../vendor/ruff_python_parser/README.hoimin.md
  revision: a8578a958702c8889dd8ad37ca813a09fe59b6a2
  working_tree: clean
  sha256: 9284faff3a13a4a441410693c217f08e652c65710591647a7c7340a214d1a41e
---

# Mapping SBOMs to artifacts

A release publishes six documents for standalone binaries and wheels on three platforms. CycloneDX JSON 1.5 records Cargo's normal and build transitive dependencies, the distribution file's SHA-256, release commit, adjusted Cargo.lock SHA-256, target, and features. Linux wheel evidence is captured inside the manylinux container, separately from the standalone host environment.[^release]

The macOS SBOM build environment follows the release build job (`macos-26`).
The packaged archive is exercised separately on `macos-15`; this runtime smoke
runner is not the environment that produced the artifact.[^current-macos-workflow][^current-macos-validator]

# Repository package versions and generator cleanup

The shipping graph contains one `hoimin-core` and one `hoimin-python`
component, each matching the `hoimin-cli` root version. Missing, duplicate and mismatched
internal components fail validation. Capture runs `cargo-cyclonedx 0.5.10`
in a private workspace and rejects a changed lockfile. The generator omits
empty dependency lists. Capture restores `dependsOn: []` on those rows before
validation. Every component must still have a dependency row and be reachable
from the root.[^issues-992-998-sbom-validator][^issues-992-998-sbom-capture]

# Publication conditions and provenance

Before generating SHA256SUMS, reject missing required SBOMs, schema violations, metadata mismatches, and inconsistent graph references. PRs changing distribution inputs and manual runs also validate the aggregate artifact.[^ci] Preserve existing protection of published releases and wheel-only PyPI uploads.[^design]

For the vendored Ruff parser, record upstream version 0.0.25 and its VCS revision,
plus the vendored path and README pinned to the hoimin release commit. The README
describes the local parser safety changes, the debug check for scratch
snapshot restoration and the removal of heap size estimates. External Ruff crates retain their
registry identities. The Cargo-derived graph records build dependencies as
build inputs. OS libraries are outside its scope.[^ruff-parser-snapshot][^ruff-parser-sbom][^release]

# Source distribution build inputs

Source distributions explicitly include the patched parser manifest,
Rust sources, provenance README and combined license notices.
The other Ruff crates are registry dependencies recorded in Cargo.lock;
the archive must not retain their former vendor directories.
Real-archive tests compare internal Python API and patched parser files with
their source bytes, and exclude untracked build/cache/scratch outputs. Cargo manifest checks compare text after CRLF-to-LF normalization, matching
Maturin's archive normalization of workspace and local dependency manifests.
Rust sources, build data, README and license notices retain raw byte checks.
The include inventory must be updated when vendored Rust modules are added or moved.[^issues-992-998-sdist-config][^issues-992-998-sdist-archive]

# Evidence and recheck conditions

The [verification record](../work/reports/2026-10-10-issue-741-sbom.md) distinguishes self-reviews, regression tests, Hypothesis, structural-mutation fuzzing, Lean model proofs, and 256 implementation comparisons. Lean proofs apply only to the model's publication gate. Local evidence does not include hosted Windows/Linux native builds or actual publication.[^review]

Recheck the correspondence between build settings and SBOM metadata when updating targets, features, the Maturin image, generator, schema, or parser.[^release]

[^release]: [Operations and retrieval](../releases/index.md).
[^design]: [Issue #741 design](../work/designs/2026-10-10-issue-741-sbom-design.md).
[^review]: [Issue #741 verification record](../work/reports/2026-10-10-issue-741-sbom.md).
[^ci]: [CI and preview selection](../ci/index.md).
[^ruff-parser-snapshot]: [Vendored parser source and patches](../../../vendor/ruff_python_parser/README.hoimin.md).
[^ruff-parser-sbom]: [Parser identity in the SBOM validator](../../../tools/sbom.py).

[^issues-992-998-sbom-validator]: [tools/sbom.py](../../../tools/sbom.py).
[^issues-992-998-sbom-capture]: [tools/capture_sbom.py](../../../tools/capture_sbom.py).

[^issues-992-998-sdist-config]: [pyproject.toml](../../../pyproject.toml).
[^issues-992-998-sdist-archive]: [tests/test_sdist.py](../../../tests/test_sdist.py).

The source archive retains the `hoimin-core` manifest, library root,
timeout definitions and [budget projection](budget-projection.md).
The archive test compares those files with the checkout.[^issues-992-998-sdist-archive]

[^current-macos-workflow]: [Release workflow](../../../.github/workflows/release.yml).
[^current-macos-validator]: [SBOM environment metadata](../../../tools/sbom.py).
