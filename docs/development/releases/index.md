# Building and releasing hoimin

Use the [change policy](../../user/reference/compatibility.md) to describe current usage, formats,
defaults and package requirements in the PR template. Keep the version floor
unless deliberately choosing a new release series; incompatible CLI or format
changes do not require an increase. Generated release notes summarize the PRs.

## Build and verify a wheel

The package is a native binary wheel, not a Python extension module. Build and smoke-test the wheel locally with:

```console
uv run maturin build --release
uv sync --frozen --no-install-project
uv run --frozen --no-sync python tests/wheel_smoke.py
uv run --no-project --python 3.15 --with packaging==26.4 python tests/wheel_smoke.py
```

The same wheel is checked with Python 3.14 and 3.15 before publication.
Python 3.15 lazy imports and unpacking in comprehensions are supported.
Import-dependent mutations remain conservative for lazy bindings.
The smoke test installs the wheel into a new environment and runs the Rust-only CLI outside this checkout. For development verification, see [the development guide](../guides/contributing.md). Start design and audit work with [the OKF catalog](../knowledge/index.md), and follow [the OKF workflow](../guides/okf-workflow.md) to keep it current with each relevant change.

```console
cargo fmt --check
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace
uv run maturin build --release
uv sync --frozen --no-install-project
uv run --frozen --no-sync python tests/wheel_smoke.py
uv run --no-project --python 3.15 --with packaging==26.4 python tests/wheel_smoke.py
```

Windows Job Object tests run on Windows and Linux hard-limit tests require a delegated cgroup v2 runner. The ordinary Linux CI job verifies the explicit best-effort path separately.

## GitHub Releases

The [required CI check](../ci/index.md#configuring-required-checks) runs before
merge. A push to `main` starts `release.yml`. A read-only job verifies that the
push SHA matches an exact PR merge commit targeting `main` in this repository.
After the change planner and any selected delegated cgroup check succeed,
the workflow reserves a `vMAJOR.MINOR.PATCH` tag on that commit, builds and checks
all three platforms, then publishes a [GitHub Release](https://github.com/HayaoSuzuki/hoimin/releases)
with generated release notes and `SHA256SUMS`:

| Platform | Standalone executable archive | Python wheel |
| --- | --- | --- |
| Windows x86_64 | `hoimin-v<VERSION>-windows-x86_64.zip` | `win_amd64` |
| Linux x86_64 | `hoimin-v<VERSION>-linux-x86_64.tar.gz` | manylinux2014 |
| macOS Apple Silicon | `hoimin-v<VERSION>-macos-aarch64.tar.gz` | macOS arm64 |

For normal use, install from [PyPI](https://pypi.org/project/hoimin/):

```console
uv tool install --python 3.14 hoimin
```

GitHub Releases retain standalone archives and wheels as release artifacts.
The standalone Linux executable is built on Ubuntu 22.04; the wheel uses
manylinux2014 for broader glibc compatibility. Wheels support Python 3.14 and 3.15.

The Linux wheel build uses an official Maturin container pinned by OCI digest.
Both the build and glibc-floor jobs mount the runner's uv-managed Python 3.14
installation read-only at `/opt/hoimin-python`. The build captures the wheel
SBOM inside Maturin. The smoke job installs its dependencies in a temporary
virtual environment inside manylinux2014.
When updating Maturin, update all three `MATURIN_VERSION` values and the Linux
`MATURIN_IMAGE` tag and digest together. Confirm that the official image index
includes `linux/amd64`; the build and disk-cleanup steps use the same image
reference. Keep the manylinux2014 compatibility and existing smoke checks.

Before publication, separate jobs exercise the verified archives outside the
checkout and the Linux wheel at glibc 2.17 with Python 3.14. See the
[artifact smoke checks](../ci/artifact-smoke.md) for runtime/ABI distinctions, evidence
artifacts and failure gates.

The workspace version in `Cargo.toml` is the minimum version for the next
release. CI chooses the higher of that minimum and the highest stable tag's
next patch version. To raise the minimum in the repository, run
`python -m tools.release set-version VERSION` to update `Cargo.toml`,
`pyproject.toml`, `Cargo.lock` and `uv.lock`. Update the local package versions
in `fuzz/Cargo.lock` and `formal/quint/connect/Cargo.lock` as well. Check both
workspaces with `cargo metadata --locked --format-version 1 --manifest-path`
and the corresponding `Cargo.toml` path. Regenerate the CLI reference with
`cargo run --locked -p hoimin-cli --example generate_cli_reference`.
When crossing a minor-version boundary, update the three shipping packages'
license exception ranges in `deny.toml`.
CI embeds the reserved version into root `Cargo.toml`, `pyproject.toml`, root
`Cargo.lock` and `uv.lock` in its build checkout, without committing version
changes back to `main`.

Source distributions include an explicit list of vendored parser build and
provenance files from `pyproject.toml`. Keep that list synchronized when adding
or moving vendored Rust modules; build/cache directories and scratch outputs
must stay outside the archive. `tests/test_sdist.py` builds a real archive and
checks the internal Python API and copied parser files byte-for-byte, including
exclusion of untracked outputs. Its `hoimin-python/Cargo.toml` check compares
text after CRLF-to-LF normalization because Maturin normalizes that workspace
manifest in the archive. It uses the declared Maturin development dependency and
Cargo metadata without compiling Rust.

Before reserving a new tag, CI checks ancestry against the highest stable
tag's commit and the release-state branch, when present. It fetches complete
history when needed. If a negative ancestry comparison still reaches a shallow
boundary, the reservation fails with an incomplete-history error. A delayed run
for an older or divergent commit with a conclusive ancestry check is skipped
without a tag, build, or release. A reservation creates the version tag and advances
`hoimin-release-state` in one atomic push when the branch needs to move.
The lease protects that branch update against a change since the remote
read. Git can omit the update when the branch already points to the requested
commit. The workflow serializes runs for the same main-push SHA, including
their reservations. Discovery of an existing tag lets a retry reuse it
even after a later commit has been released. If the release-state branch is
visible before its stable tag, the reservation reads again before choosing a new
version. It fails if the retry budget runs out before it can recover or reserve
a tag. After an uncertain push, including a timeout, it checks for the tag even
on the final attempt.
[Reservation model and overlap witness](../../../formal/quint/README.md#release-tag-reservation).

The workflow creates `hoimin-release-state` on the first new reservation. Reserve
that branch for automation: do not delete, rewind, or push application changes
to it. Repository rules must allow the workflow to create/update this branch
and create version tags. Version tags are never overwritten; if either update
is rejected, the atomic push writes neither ref.

The [release-state infrastructure project](../../../infra/github-release-state/README.md)
defines deletion and non-fast-forward protection for this ref. It permits the
workflow's direct fast-forward reservation updates without requiring a PR or
status checks. Its separate `v*` tag rule forbids deleting or changing an existing
version tag while permitting new reservations. Apply and verify that project to
enable these GitHub rules.

All concurrent automated reservations must use this protocol; manually created
tags or runs of an older workflow do not participate in its shared lease.

Packaging changes and manual runs without a tag build three-platform preview packages
(`-dev.<RUN_ID>`) and retain them
as Actions artifacts. They do not create tags or releases. Older previews of the
same PR are cancelled. The preview preparation job has read-only permissions;
only the merged-commit tag reservation, provenance, and publication jobs can write.
See [CI selection](../ci/index.md) for conservative fallback and classification.
For a manual check:

```console
gh workflow run release.yml --ref <BRANCH>
```

If the release fails on `main`, rerun the failed jobs of that **Build and
release** run. The release reuses the tag for the same commit and resumes a
draft release. It reads all pages of the release inventory and requires an
unambiguous result for the reserved tag before creating or resuming a draft.
Before creating a draft, it resolves the current Git tag and requires the
commit used by the build.
After a create request, a fresh inventory read can confirm the draft even if
the create response was lost. [GitHub release inventory](https://docs.github.com/en/rest/releases/releases#list-releases).
If creation succeeded and a complete listing still omits the tag, the job
reads again after delays of 1, 2, 4, 8 and 16 seconds. It never repeats the
create request. A failed, malformed or ambiguous read stops publication.
If visibility still lags, rerun the failed jobs of the original run.

The job checks the draft assets, keeps matching files, and uploads only missing
or mismatching files to the selected release ID. Before deleting a file for
replacement, the job confirms that the same name and asset ID still refer to
a mismatching asset. It keeps an asset that now matches the checksum. If
the required name has disappeared, it uploads without deletion. A different
ID for a mismatching file or an ambiguous listing stops the job, so a retry
can plan from the current inventory. If a deletion request reports an error,
the job rereads the draft. It uploads if the name is absent, keeps a matching
asset, and skips a replacement whose original nonmatching asset is still
present. After asset writes, it verifies
the complete inventory even if the upload command reports an error. For an
already published release, the job verifies its required
assets against the run's checksum manifest after a direct read confirms the
release's ID, tag, and published full-release status. It leaves those assets
untouched.
Before each asset deletion, upload, or publish request, the job reads the
release by ID, checks its reserved tag, draft status, and `prerelease: false`,
and resolves the Git tag again. A failed read or a mismatch stops the job.
The final draft response must also include every required asset in the
uploaded state, each with the verified SHA-256 digest. The release read,
Git tag read, and write are separate GitHub requests. A change between them
can still affect the write.
[Git references](https://docs.github.com/en/rest/git/refs#get-a-reference).
After the publish request, the job reads the release by ID and checks its tag,
`draft: false`, and `prerelease: false`. Both a new publication and a retry
of an already published release require a matching asset listing and a
final Git tag read that resolves to the build commit. These reads can also
confirm publication if GitHub applied the request before its reply was lost.
The job exports the SHA-256 of the manifest used in the final asset verification
to the automatic PyPI dispatch.
All three builds and wheel smoke tests must succeed before publication.
Manually pushing a tag does not trigger this workflow.

Build archives, the verified archive, and evidence artifacts include the
producing attempt number in their names. Validation downloads the three
individual artifact IDs emitted by the build jobs. A partial rerun can use
successful builds from a previous attempt through their retained job outputs.
If a required ID or archive is missing, the download step fails.
[Workflow reruns](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/re-run-workflows-and-jobs).

Publication explicitly uses GitHub's `make_latest=legacy` selection by version
and date, so a delayed older release does not become `Latest` merely by finishing
last. There is no separate client-side read/compare/update of `Latest` that could
race with another run. The GitHub API owns that selection; local tests check the
outgoing request, while hosted execution remains the integration check.

The repository enables automatic publication with `PYPI_AUTO_PUBLISH=true`:
GitHub Release, a separate publication-only
`release.yml` dispatch, TestPyPI upload and verification, then PyPI upload and
verification. Unsetting the variable or setting it to `false` disables automatic
dispatch without stopping GitHub Releases. Each unchanged wheel carries its original single-subject SLSA
build attestation and a publish attestation. Protected upload jobs have only
OIDC permission and execute no checked-out code. Manual recovery uses the same
TestPyPI gate. See [PyPI publishing](pypi-publishing.md) for registration values,
initial hosted verification, enablement and partial-publication recovery.

## Release retention and recovery

Run **Release and cache maintenance** manually on `main` to preview the
eligible Actions IDs. The equivalent local command is
`python -m tools.release_maintenance` with authenticated `gh`. The scheduled
run at 17:43 UTC performs the cleanup. A push to `main` checks only PR caches.
Both paths limit deletion to 60 IDs per category per run. The next scheduled
run picks up any remaining IDs and caches saved after a merge.

| Data | Retention |
| --- | --- |
| Published archives, wheels, SBOMs, checksum list, tags, signatures and attestations | The cleanup job has read-only access to repository contents and no attestation write permission. |
| Smoke reports, provenance bundles, logs and other diagnostic artifacts | Existing Actions retention applies. Cleanup never selects them. |
| Three platform archives and the verified archive from a successful release push | Eligible seven full days after GitHub publication. The push keeps the repository's normal artifact expiry, so a slow or failed publication can still use its previous job outputs until that expiry. |
| New PR and manual preview archives | Seven days from upload. They cannot publish a release. |
| PyPI staging wheels | Seven days from preparation. Recovery reads the published release and verifies its original attestations. |
| PR caches | Only exact `refs/pull/<number>/merge` entries whose PR is closed and merged. Branch caches stay in place. |

Before removing an intermediate archive, the job matches its run ID and
commit to a successful `release.yml` push on `main`. It requires a unique
stable tag at that commit, a public full release with a publication timestamp,
and all 13 expected uploaded assets with SHA-256 metadata. It recognizes
the four exact archive names with or without an attempt suffix. Earlier
`pull_request_target` runs have a different source identity and are excluded.
The check uses GitHub metadata and does not reverify signatures.

After an intermediate expires, a partial rerun that downloads its ID can
fail. Use [PyPI recovery](pypi-publishing.md) for an already published
release. Before publication, rerun the original workflow with all necessary
producer jobs if previous outputs have expired. Never replace public files
with rebuilt bytes.

The Lean model proves the publication boundary and the effect of a finite
sequence of absent draft reads. The 32 `internal-fixture` rows vary the
archive category, run outcome, commit match and publication time. The
adapter compares the selected IDs. Quint and the shell fixture check delayed
visibility and exhaustion. Neither model assumes an upper bound on GitHub
propagation. Run `pytest tests/test_release_maintenance.py tests/test_release.py`
to check the adapters locally.

## GitHub build provenance

The validation job checks each platform artifact's SHA-256 before extracting
it into a separate directory. Each platform provides its standalone archive,
wheel, and both SBOMs. Validation assembles the release and writes
`SHA256SUMS` after checking the inventories and SBOMs.
Interrupted assembly can be retried. The next attempt reclaims the marked
draft under its filesystem leases and preserves any existing destination.

New merged-PR releases attest all thirteen validated files: three standalone
archives, three wheels, six SBOMs, and `SHA256SUMS` itself. The attestation and
publication jobs download the `verified-release-<attempt>` artifact using the
validation job's artifact ID. The smoke, attestation, and publication jobs
compare the ZIP with the SHA-256 emitted by validation before extracting it.
Successful assembly also emits the SHA-256 of the manifest it installed.
After extraction, each consumer checks the asset inventory, SBOM metadata
and digests, and exact manifest bytes against that assembly digest.
The smoke scripts copy the selected package to a private temporary directory
and check its SHA-256 against the validated manifest before use. Standalone
archive extraction and the Linux wheel ABI and install checks consume those
copies. The evidence records the SHA-256 of the package that was exercised.
The attestation job supplies the action with the names and digests from that
verified manifest, including a digest of the manifest itself. It uses the
same values for the aggregate statement and the individual wheel
statements required by PyPI. Before verifying the aggregate signature and
build identity, the job checks each required pathname against the approved
digests. [Pinned attestation subject inputs](https://github.com/actions/attest/blob/1e69f48acb82d1966a394da916b4c1698aa569d6/action.yml#L6-L35).

GitHub stores the signed provenance separately; no new Release attachment is
added, and attestation does not change the distribution format or version floor.
Older releases made before this workflow change do not acquire provenance.

Within the GitHub build phase, only the attestation job has `id-token: write`
and `attestations: write`. The later index upload jobs have OIDC permission
without GitHub attestation-write permission.
It uses the commit-pinned official `actions/attest` action and hosted runners.
PR previews and manual validation runs remain read-only and do not generate
attestations. Public repositories are eligible on all current GitHub plans;
see [GitHub's availability and permissions documentation](https://docs.github.com/en/actions/how-tos/secure-your-work/use-artifact-attestations/use-artifact-attestations).

The workflow distinguishes these identities:

| Identity | Meaning and check |
| --- | --- |
| `prepare.commit` / `checkout_commit` | The reserved tag's merged commit, checked against `git rev-parse HEAD` and every SBOM's source metadata |
| `source_sha` | The event source (`github.sha`), required to equal the checkout commit; checked against the attestation certificate with `--source-digest` |
| `workflow_sha` | The revision of `release.yml` (`github.workflow_sha`), checked separately with `--signer-digest`. |
| `workflow_ref` | The workflow expects `release.yml@refs/heads/main` in this repository. PyPI uses the top-level workflow for the certificate's Build Config URI. Signature verification also requires `release.yml` as the signer. |

The builder adjusts manifests and lockfiles to `prepare.version` after checkout,
as before. Provenance identifies the source commit and workflow, including that
version-adjustment procedure; it does not claim an unmodified working tree.
The attestation job requires both the same checkout SHA and the top-level
`release.yml` identity before signing.

### Verify downloaded files

Use a GitHub CLI supporting `--source-digest` and `--signer-digest` (check
`gh attestation verify --help`). Choose the release commit and workflow revision
from trusted repository history and the intended merged-PR run, independently
of the downloaded files. The release tag is a lightweight tag on the release
commit; `gh api repos/HayaoSuzuki/hoimin/commits/<TAG> --jq .sha` can resolve it.
The run's **Record source and workflow identities** step reports the expected
workflow revision. Do not simply accept arbitrary identities from a bundle.

```bash
REPO=HayaoSuzuki/hoimin
TAG='v<VERSION>'
RELEASE_COMMIT='<EXPECTED_40_HEX_RELEASE_COMMIT>'
WORKFLOW_COMMIT='<EXPECTED_40_HEX_WORKFLOW_COMMIT>'
gh release download "$TAG" --repo "$REPO" --dir release-assets
cd release-assets
sha256sum --check SHA256SUMS
for asset in *; do
  gh attestation verify "$asset" --repo "$REPO" \
    --signer-workflow "$REPO/.github/workflows/release.yml" \
    --source-digest "$RELEASE_COMMIT" --signer-digest "$WORKFLOW_COMMIT" \
    --deny-self-hosted-runners
done
```

Replace `v<VERSION>` and the two SHA placeholders before running. On macOS,
use `shasum -a 256 -c SHA256SUMS`. Verify every file, including the checksum
list. `gh` validates the signature and subject digest as well as the selected
repository, workflow and source policy. See the
[CLI verification reference](https://cli.github.com/manual/gh_attestation_verify).
Checksums alone cannot detect replacement of both an asset and its checksum list.

For a negative check, copy a downloaded file to a separate directory, append a
byte, and run the same verification command on that copy: it must fail.
The unchanged file must also fail with `--repo actions/attest`, or with
`--source-digest 0000000000000000000000000000000000000000`.
The publishing workflow runs these three checks against its newly generated
bundle before permitting publication, avoiding dependence on attestation API
indexing delays. It preserves the bundle, per-file verified JSON and identities
in the `provenance-evidence-<attempt>` Actions artifact, including partial results if
verification fails after generation. These files are diagnostic evidence, not
an additional trusted authority; verification must still enforce the policy.

### Failures, retries and first hosted verification

If source identity, attestation generation, any positive or negative verification,
or evidence upload fails, the dependent publication job does not run.
Rerun the failed jobs of the same **Build and release** run after resolving the
failure. The release reuses the reserved tag, regenerates proof for the files
from that attempt, resumes a draft, and
retains the existing guard that leaves public Release assets unchanged.
A rerun can register another proof for rebuilt bytes, but cannot replace an
already public Release with them. Verify the actually downloaded public bytes;
do not assume the newest run's artifact matches an older publication.

For the first release after changing this workflow,
inspect `identity.txt` and the thirteen verification results in
`provenance-evidence-<attempt>`. Download that public Release and verify every
file with the trusted SHAs. Compare its files byte-for-byte with the verified
artifact selected by that attempt and confirm the six SBOM artifact hashes
match their associated archives and wheels.
Local tests cover the Python validator and workflow control flow; they do not
issue a GitHub OIDC certificate or establish the observed identity of the
new `main` push release. Record those actual results before claiming hosted
verification is complete.

The first hosted integration completed for
[v0.3.4](https://github.com/HayaoSuzuki/hoimin/releases/tag/v0.3.4) in
[run 38052986762](https://github.com/HayaoSuzuki/hoimin/actions/runs/38052986762).
The observed `pull_request_target` certificate identifies
`c08574663a363228fed310fbf75157831b4a5669` as both the source and workflow
revision, matching the checkout and reserved tag. All thirteen public files
verified with that repository, workflow and both digests and matched
`verified-release` byte-for-byte; the six SBOM artifact digests also matched.
Independent checks of modified bytes, another repository, an unexpected source,
and an unexpected workflow all failed verification. See the
[verification record](../work/reviews/2026-10-10-issue-750-release-provenance.md#マージ後の実機検証)
and [recorded certificate attributes and digests](../work/reviews/2026-10-10-issue-750-hosted-verification.json).
This is evidence for that run and release; repeat the checks after changing the
trigger, signing workflow, artifact handling, permissions, or verification tools.

Build provenance identifies a producing workflow and source under the stated
policy. It does not establish reproducible builds, freedom from vulnerabilities,
OS code signing, or notarization. PyPI publish attestations remain a separate
mechanism; the index publication pipeline described above preserves both proofs.

## Release SBOMs

Every standalone archive and wheel has a separate CycloneDX 1.5 JSON SBOM:
`hoimin-v<VERSION>-<PLATFORM>-<KIND>.cdx.json`. `<PLATFORM>` is
`windows-x86_64`, `linux-x86_64`, or `macos-aarch64`; `<KIND>` is
`standalone` or `wheel`. All six documents are GitHub Release assets covered
by `SHA256SUMS`. The aggregate `verified-release-<attempt>` Actions artifact also
contains all twelve assets and their checksums on selected PR previews and manual runs.

Download and verify a release (substitute the actual version):

```console
gh release download v<VERSION> --repo HayaoSuzuki/hoimin --dir release-assets
cd release-assets
sha256sum --check SHA256SUMS
```

Use `shasum -a 256 -c SHA256SUMS` on macOS. Each document's metadata records
the release commit, target triple, `--no-default-features`, build environment,
`rustc -vV`, and the SHA-256 of the release-version-adjusted `Cargo.lock`.
`hoimin:artifact:name` and `hoimin:artifact:sha256` identify the exact archive
or wheel described. Release manifests and lockfiles use LF on every OS so
all builds describe identical lockfile bytes.

These SBOMs describe Cargo's normal and build dependency graph, including
transitive packages and Cargo package URLs. Build dependencies can affect
compilation without being present in the executable. This is not a complete
binary inventory: OS libraries, bundled C sources within crates, toolchains,
and other system software are not exhaustively analyzed. Python development
and test packages and the separate fuzz workspace are excluded. Existing
`cargo audit` and `uv audit` continue independently.

The Linux wheel graph is captured inside the same manylinux2014 Maturin
container used to build it. The Linux standalone graph is captured on the
Ubuntu 22.04 host. Windows and macOS also receive separate documents for
their two distribution forms. The capture runs after version adjustment,
using the same target and Cargo feature flags as the build.

The vendored Ruff parser is identified through a commit-qualified Cargo
package URL. Its pedigree, upstream package version (`0.0.25`), Ruff VCS
revision, and commit-pinned `README.hoimin.md` link identify the source
snapshot and the parser safety adaptations.
The README hash identifies the local-change description; the release commit
identifies the complete vendored parser source tree. Aligned external Ruff
crates retain their captured crates.io package identities and metadata;
the lockfile records their versions and checksums.

Generation uses `cargo-cyclonedx 0.5.10`. Capture restores explicit empty
`dependsOn` arrays for leaf nodes. JSON validation uses `jsonschema 4.26.0`
and checked-in official schemas, without network schema retrieval.
Capture runs locked Cargo metadata in a private workspace, then compares
lockfile bytes after generation. A changed lockfile invalidates the result.
CI rejects missing, empty, malformed, mismatched, or internally inconsistent
SBOMs before producing checksums or publishing. It also checks that all six
documents name the same lockfile digest. Already published releases retain
the existing protection against replacement; PyPI still uploads only wheels.

When changing the Cargo feature flags, target matrix, Maturin image, generator,
or vendored parser version, update the SBOM metadata contract and tests with
the build configuration. See the [design](../work/designs/2026-10-10-issue-741-sbom-design.md)
and [verification record](../work/reports/2026-10-10-issue-741-sbom.md)
for the tested scope and native-platform limitations.

The release tool stamps `hoimin-cli`, `hoimin-core` and `hoimin-python` with the
workspace version in `Cargo.lock`. The shipping SBOM uses `hoimin-cli` as its
root and requires one matching-version component for each internal library.
The source distribution includes the `hoimin-core` manifest, its timeout types
and its budget projection implementation.
