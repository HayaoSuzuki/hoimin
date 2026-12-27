# Publishing hoimin wheels and build provenance

`release.yml` builds GitHub Releases and can automatically publish their exact
wheels to TestPyPI and then PyPI. Each wheel carries two attestations: its
original build-time SLSA provenance and a publish attestation. Publication uploads
the validated release wheels without rebuilding or changing their contents.

Automatic publication is enabled for this repository through
`PYPI_AUTO_PUBLISH=true`. Leaving the variable unset or setting it to `false`
disables automatic dispatch while allowing GitHub Releases to continue.
The previous `publish-pypi.yml` manual entry point is retired.

## Publication order

1. CI runs before merge. On a `main` push, `release.yml` verifies that the SHA
   matches the merged PR, checks any required cgroup result, then builds, validates and
   publishes the GitHub Release.
   Both PR previews and stable builds check the assembled wheels before
   installing the manifest. Signing repeats the check. Each platform must
   have exactly one `py3-none` wheel for the build version.
   The Linux wheel must list `manylinux2014_x86_64` and
   `manylinux_2_17_x86_64` once each, in either order. Two Linux filenames
   for the same release fail this check.
   `release.yml` signs the existing complete asset inventory and separately signs
   each of the three wheels with a single-subject SLSA statement.
   Keeping `release.yml` as the top-level workflow gives the certificates the
   Build Config URI expected for the registered PyPI publisher.
2. When the repository variable `PYPI_AUTO_PUBLISH` equals `true`, an
   `actions: write` job dispatches a publication-only run of `release.yml` on
   `main`, passing the release tag, the original build commit SHA, and the
   SHA-256 of the `SHA256SUMS` used to verify the published assets. The
   dispatch step uses the GitHub CLI with workflow inputs. The index uploads
   run under the registered Trusted Publisher and its environments.
   [GitHub workflow dispatch](https://docs.github.com/en/rest/actions/workflows#create-a-workflow-dispatch-event).
3. The publication run resolves the tag in its checkout and checks that it
   still points to the supplied commit before downloading any wheels or
   `SHA256SUMS`. It downloads them by GitHub asset ID and rereads the same release
   by ID and requires the expected tag, published full-release status, and the
   same required filenames and asset IDs. The exact Linux filename must match
   the manifest and the attestation subject throughout the run.
   It checks any digests GitHub supplies and resolves
   the current Git tag, including any annotated tag objects, to the same commit
   that the workflow selected from its checkout. It checks the SHA-256 of the
   downloaded manifest before using its contents to verify the wheels. It then
   checks wheel metadata and licenses. The digests from that manifest also
   identify the prepared wheels, their original build attestations and the
   final staged copies.
   It converts the original bundles to PEP 740 without changing their signed
   statement bytes. The manifest and signature checks also cover older assets
   without a GitHub-reported digest.
   [GitHub release asset downloads](https://docs.github.com/en/rest/releases/assets#get-a-release-asset) ·
   [Git references](https://docs.github.com/en/rest/git/refs#get-a-reference) ·
   [Annotated Git tags](https://docs.github.com/en/rest/git/tags#get-a-tag).
4. The protected `testpypi` job publishes the three wheels with SLSA and publish
   attestations. A separate read-only job downloads all three wheels and both
   attestations, verifies signatures and identities, pins the build source and
   workflow revisions to the tag commit, and compares SHA256 with GitHub bytes.
5. Only successful TestPyPI verification permits the protected `pypi` upload.
   A final read-only job performs the same checks against production PyPI.

The automatic publisher dispatch is a separate Actions run. Watch both runs;
a successful GitHub Release build alone does not mean PyPI publication passed.
For a manual recovery, `pypi_tag` can be supplied on its own. Provide the full
`pypi_commit` SHA or the original `pypi_manifest_sha256` when the recovery
must match a specific build or set of release assets.
An empty `pypi_tag` retains the existing manual build-preview behavior and
never publishes to either index. PR previews never dispatch PyPI publication.

## Restoring publisher configuration

The account owner must register a publisher on **both** indexes. Existing
`publish-pypi.yml` registrations do not authorize the new workflow.

- [PyPI hoimin publishing settings](https://pypi.org/manage/project/hoimin/settings/publishing/)
- [TestPyPI hoimin publishing settings](https://test.pypi.org/manage/project/hoimin/settings/publishing/)

| Field | PyPI | TestPyPI |
| --- | --- | --- |
| GitHub owner | `HayaoSuzuki` | `HayaoSuzuki` |
| Repository | `hoimin` | `hoimin` |
| Workflow filename | `release.yml` | `release.yml` |
| Environment | `pypi` | `testpypi` |

Use an ordinary publisher for the existing `hoimin` project, not a pending
publisher for a new project. No API token or repository secret is required.
Both upload jobs are directly in `release.yml`. A reusable upload workflow
would change the OIDC `job_workflow_ref` used to select the publisher and is
therefore deliberately not used.

In [GitHub environments](https://github.com/HayaoSuzuki/hoimin/settings/environments),
retain the `pypi` and `testpypi` environments and restrict their deployment
branches to `main`. Required reviewers cause an approval pause; fully automatic
publication requires these environments to allow upload without a reviewer.
Account registration and environment protection are external settings; merging
this change does not install or enable them.

## Bootstrap for a newly configured publisher

The repository's bootstrap is complete; see the [hosted verification record](#verification-scope-and-references).
The following procedure is for a newly configured or replacement publisher.
Keep `PYPI_AUTO_PUBLISH` unset until setup is complete. Choose a GitHub Release
whose original build includes the three single-wheel statements. Earlier versions
cannot be repaired by resigning their
wheels in a publication job, and existing PyPI files cannot gain attestations
retroactively. Do not use an already-published legacy version for bootstrap.

First publish the new tag only to TestPyPI:

```sh
gh workflow run release.yml --repo HayaoSuzuki/hoimin --ref main \
  -f pypi_tag=vX.Y.Z -f pypi_production=false
```

Review the publication run: all three TestPyPI wheels and both predicates must
verify. Then publish the same bytes to production through the same gate:

```sh
gh workflow run release.yml --repo HayaoSuzuki/hoimin --ref main \
  -f pypi_tag=vX.Y.Z -f pypi_production=true
```

The already-complete TestPyPI publication is verified again instead of uploaded
again. After both index checks pass, remove the obsolete `publish-pypi.yml`
publishers and enable automatic publication for future merged releases:

```sh
gh variable set PYPI_AUTO_PUBLISH --repo HayaoSuzuki/hoimin --body true
```

The variable can also be set in [repository Actions variables](https://github.com/HayaoSuzuki/hoimin/settings/variables/actions).
Delete it or set it to `false` to disable future automatic dispatches. This does
not cancel a publication already dispatched. Manual recovery explicitly opts
into a run and remains available while automatic dispatch is disabled.

## Failures and recovery

Missing or invalid original build evidence, wrong repository/workflow/source,
changed bytes, metadata/license mismatches, and malformed index evidence stop
publication. TestPyPI verification must succeed before production upload can
start. A production verification failure marks the publication run failed.
Files that PyPI already accepted and the public GitHub Release remain available.

Before each upload, the index is inspected. On a version-level HTTP 404,
inspection verifies the three staged wheels and their original SLSA build
attestations. Each attestation must match its wheel's filename and digest,
the expected GitHub workflow, and the source and signer commit. Upload
starts only after all three pass. After upload, verification hashes the three
staged wheels before the first index request and uses those digests for every
attempt. A missing or unreadable staged wheel fails verification before that
request. Verification retries HTTP 404 responses with exponential backoff
(10, 20, 40 seconds, then capped at 60 seconds) for a
600-second propagation budget, with at most 61 attempts. Request and verification
time count against that budget; an in-flight request can finish after it expires.
The entire verification job, including setup, is limited to 15 minutes. Each retry
logs its index, version and remaining budget. Other HTTP errors and invalid bytes,
publisher identities or attestations fail immediately. A retry never bypasses the
complete inventory, wheel and signature checks.

Inspection propagates other HTTP errors; they are never interpreted as an empty index.
An existing publication is reused only if its exact three files, downloaded
bytes and both cryptographic attestations verify. Partial publication, legacy
publish-only evidence, wrong digests and duplicate predicates fail. The action
keeps `skip-existing` disabled; it does not silently repair partial uploads.

Verification runs even if the upload action reports an error. This handles a
lost response after the index accepted all files, as well as a duplicate
response when a concurrent run finished publishing first. The workflow succeeds
only after verifying all three index files and their attestations. An artifact
download failure still stops the job.

When no files were accepted, correct the settings and retry the same tag. A
retry skips the upload if inspection verifies a complete publication. For
partial publication, inspect the files and create a new release version if
necessary. Never delete files expecting to reuse filenames.
Multiple valid original signatures from a build rerun are all checked and one
is selected deterministically. No candidate with the matching wheel subject
may fail cryptographic verification.

A workflow/code fix requires a new manual dispatch on updated `main` because
GitHub Re-run retains the original workflow revision. Manual recovery fetches
original build bundles from GitHub's attestation service, so it does not depend
on a seven-day Actions artifact. It neither rebuilds nor relabels wheels.
For recovery after a filename validation failure, use the tag, commit and
manifest digest from the original dispatch. After confirming the intended
production release, run the following with those values. This starts with
TestPyPI and verifies it before uploading to PyPI.

```sh
gh workflow run release.yml --repo HayaoSuzuki/hoimin --ref main \
  -f pypi_tag="${TAG:?}" -f pypi_commit="${COMMIT:?}" \
  -f pypi_manifest_sha256="${MANIFEST_SHA256:?}" -f pypi_production=true
```

Concurrent uploads are serialized per index and version. Different release
versions do not replace each other's pending uploads.

## Verify a downloaded release

Use the pinned tooling from this repository with Python 3.14 and GitHub CLI:

```sh
uv sync --frozen --no-install-project --only-group provenance
uv run --frozen --no-sync python -m tools.pypi_provenance verify \
  --index pypi --tag vX.Y.Z --commit EXPECTED_40_HEX_RELEASE_COMMIT \
  --directory github-release-wheels
```

The directory must contain the three original GitHub wheels. The verifier
retrieves index wheels and evidence through the JSON and Integrity APIs. It
requires `HayaoSuzuki/hoimin`, build workflow `release.yml`, the expected source
and build-workflow commit, a GitHub-hosted builder, and one attestation of each
supported predicate. The expected commit comes from the reviewed release tag,
not from an untrusted statement. Use `--index testpypi` for TestPyPI.
The publish certificate can refer to a later publication-run revision; it is
not treated as the original build source. Provenance does not establish
reproducibility, absence of vulnerabilities, or OS code signing.

## Verification scope and references

Local tests exercise orchestration and real recorded GitHub signature rejection.
They do not establish successful OIDC token exchange or uploads under the new
publisher registrations. Hosted bootstrap on 2026-10-11 JST verified v0.3.6 on
both indexes, including downloaded bytes, both predicates, original build
identity and five rejection cases. Automatic dispatch was enabled afterward.
See the [hosted verification record](../work/reviews/2026-10-11-issue-771-hosted-verification.md)
and its [public evidence](../work/reviews/2026-10-11-issue-771-hosted-verification.json).

- [PyPI attestation limits](https://docs.pypi.org/attestations/)
- [Bundle conversion and upload](https://docs.pypi.org/attestations/producing-attestations/)
- [Integrity API](https://docs.pypi.org/api/integrity/)
- [Trusted Publisher setup](https://docs.pypi.org/trusted-publishers/adding-a-publisher/)
- [Implementation and self-review](../work/reviews/2026-10-10-issue-771-pypi-provenance.md)
