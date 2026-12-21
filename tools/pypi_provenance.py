"""Verify and stage build provenance for unchanged release wheels."""

from __future__ import annotations

import argparse
import base64
import hashlib
import http
import json
import logging
import os
import re
import shutil
import stat
import subprocess
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

from pypi_attestations import Attestation, Distribution, GitHubPublisher
from sigstore.models import Bundle

from tools.ci_selection import object_mapping
from tools.pypi_release import new_staging_output, prepare_wheels, sha256
from tools.pypi_release_source import download_release_source
from tools.pypi_staging import draft_entries, open_draft_file, reclaim_staging_output
from tools.release_file import digest_release_file, open_release_file
from tools.release_policy import (
    RELEASE_PLATFORMS,
    SEMVER,
    matches_wheel_inventory,
    stable_wheel_version,
)

REPOSITORY = "HayaoSuzuki/hoimin"
WORKFLOW = "release.yml"
SLSA = "https://slsa.dev/provenance/v1"
PUBLISH = "https://docs.pypi.org/attestations/publish/v1"
INDEXES = {"pypi": "https://pypi.org", "testpypi": "https://test.pypi.org"}
PREDICATES = {SLSA, PUBLISH}
PROPAGATION_ATTEMPTS = 61
PROPAGATION_SECONDS = 600
PROPAGATION_INTERVAL = 10
PROPAGATION_MAX_INTERVAL = 60
LOGGER = logging.getLogger(__name__)


def statement_of(value: object) -> dict[str, object]:
    envelope = object_mapping(object_mapping(value)["envelope"])
    encoded = envelope["statement"]
    if not isinstance(encoded, str):
        msg = "Invalid encoded attestation statement"
        raise TypeError(msg)
    return object_mapping(json.loads(base64.b64decode(encoded, validate=True)))


def statement_types(
    values: list[dict[str, object]], name: str, digest: str
) -> set[str]:
    types: list[str] = []
    for value in values:
        statement = statement_of(value)
        if statement.get("subject") != [{"name": name, "digest": {"sha256": digest}}]:
            msg = "Expected exactly one matching wheel subject"
            raise ValueError(msg)
        predicate = statement.get("predicateType")
        if not isinstance(predicate, str):
            msg = "Missing predicate type"
            raise TypeError(msg)
        types.append(predicate)
    if len(types) != len(PREDICATES) or set(types) != PREDICATES:
        msg = "Expected one SLSA and one publish attestation"
        raise ValueError(msg)
    return set(types)


def check_inventory(data: dict[str, object], expected: dict[str, str]) -> None:
    records = data.get("urls")
    if not isinstance(records, list):
        msg = "Missing index file inventory"
        raise TypeError(msg)
    actual: dict[str, object] = {}
    for value in records:
        record = object_mapping(value)
        name = record.get("filename")
        if (
            not isinstance(name, str)
            or name in actual
            or record.get("yanked") is not False
        ):
            msg = "Duplicate, invalid or yanked index file"
            raise ValueError(msg)
        actual[name] = object_mapping(record["digests"]).get("sha256")
    if actual != expected:
        msg = "Partial or mismatching index publication; refusing automatic repair"
        raise ValueError(msg)


def run_gh(arguments: list[str], *, cwd: Path | None = None) -> None:
    gh = shutil.which("gh")
    if gh is None:
        msg = "GitHub CLI is required"
        raise FileNotFoundError(msg)
    subprocess.run(  # noqa: S603 -- resolved executable, separate arguments, no shell
        [gh, *arguments],
        cwd=cwd,
        check=True,
        timeout=120,
        stdout=subprocess.DEVNULL,
    )


def verify_build(wheel: Path, bundle: Path, commit: str) -> None:
    if re.fullmatch(r"[0-9a-f]{40}", commit) is None:
        msg = "Expected full release commit SHA"
        raise ValueError(msg)
    run_gh(
        [
            "attestation",
            "verify",
            str(wheel.resolve()),
            "--bundle",
            str(bundle.resolve()),
            "--repo",
            REPOSITORY,
            "--signer-workflow",
            f"{REPOSITORY}/.github/workflows/{WORKFLOW}",
            "--source-digest",
            commit,
            "--signer-digest",
            commit,
            "--deny-self-hosted-runners",
            "--predicate-type",
            SLSA,
        ]
    )


def _copy_attested_file(
    source: str | Path, destination: str | Path, *, receipt: bytes
) -> None:
    with (
        open_release_file(Path(source)) as payload,
        open_draft_file(Path(destination), receipt) as draft,
    ):
        shutil.copyfileobj(payload, draft)
        draft.flush()
        # The pathname can be replaced between the write and metadata updates.
        attributes = os.fstat(payload.fileno())
        fd = draft.fileno()
        if os.utime in os.supports_fd:
            os.utime(fd, ns=(attributes.st_atime_ns, attributes.st_mtime_ns))
        os.fchmod(fd, stat.S_IMODE(attributes.st_mode))


def _copy_attested_files(
    staged: Path, draft: Path, approved: dict[str, str], *, receipt: bytes
) -> None:
    if draft_entries(staged) != approved.keys():
        msg = "source inventory differs from the verified bundle"
        raise ValueError(msg)
    failures = []
    for name in sorted(approved):
        source, destination = staged / name, draft / name
        try:
            _copy_attested_file(source, destination, receipt=receipt)
        except OSError as error:
            failures.append((str(source), str(destination), str(error)))
    if failures:
        raise shutil.Error(failures)


def _release_distribution(wheel: Path) -> Distribution:
    return Distribution(name=wheel.name, digest=digest_release_file(wheel))


def _select_build_attestation(
    wheel: Path, wheel_digest: str, commit: str, download: Path
) -> Attestation:
    download.mkdir()
    run_gh(
        [
            "attestation",
            "download",
            str(wheel.resolve()),
            "--repo",
            REPOSITORY,
            "--predicate-type",
            SLSA,
        ],
        cwd=download,
    )
    candidates = list(download.glob("*.jsonl"))
    if len(candidates) != 1:
        msg = "Missing GitHub build attestations"
        raise ValueError(msg)
    matching: list[Attestation] = []
    with open_release_file(candidates[0]) as source:
        lines = source.read().decode("utf-8").splitlines()
    for number, line in enumerate(lines, start=1):
        # CLI JSONL contains bare bundles, not GitHub API wrappers.
        bundle = Bundle.from_json(line)
        value = Attestation.from_bundle(bundle)
        statement = statement_of(value.model_dump(mode="json"))
        if statement.get("subject") != [
            {"name": wheel.name, "digest": {"sha256": wheel_digest}}
        ]:
            continue
        bundle_path = download / f"selected-bundle-{number}.json"
        with bundle_path.open("x", encoding="utf-8") as destination:
            destination.write(line)
        # A same-subject invalid signature is fatal, not a reason to fall back.
        verify_build(wheel, bundle_path, commit)
        value.verify(
            GitHubPublisher(repository=REPOSITORY, workflow=WORKFLOW),
            _release_distribution(wheel),
        )
        matching.append(value)
    if not matching:
        msg = "Missing original single-wheel build attestation"
        raise ValueError(msg)
    # Rerunning the original build may add equivalent valid signatures.
    # Verify all matching candidates, then choose deterministically.
    return min(matching, key=lambda value: value.model_dump_json())


def stage(  # noqa: PLR0913 -- existing staging inputs plus the expected manifest
    tag: str,
    commit: str,
    assets: Path,
    release_json: Path,
    output: Path,
    *,
    expected_manifest_sha256: str | None = None,
) -> None:
    # Nothing is staged in the destination until all three signatures verify.
    if os.path.lexists(output):
        reclaim_staging_output(output)
        msg = "Output already exists"
        raise ValueError(msg)
    with tempfile.TemporaryDirectory(prefix="hoimin-pypi-stage-") as temporary:
        root = Path(temporary)
        staged = root / "dist"
        wheel_digests = prepare_wheels(
            tag,
            release_json,
            assets,
            staged,
            expected_manifest_sha256=expected_manifest_sha256,
        )
        approved = wheel_digests.copy()
        for name, wheel_digest in wheel_digests.items():
            wheel = staged / name
            if sha256(wheel) != wheel_digest:
                msg = f"prepared wheel differs from SHA256SUMS: {name}"
                raise ValueError(msg)
            download = root / wheel.name
            selected = _select_build_attestation(wheel, wheel_digest, commit, download)
            attestation = wheel.with_suffix(".whl.slsa.attestation")
            data = selected.model_dump_json().encode("utf-8")
            with attestation.open("xb") as sidecar:
                sidecar.write(data)
            approved[attestation.name] = hashlib.sha256(data).hexdigest()
        with new_staging_output(output, approved=approved) as (draft, receipt):
            _copy_attested_files(staged, draft, approved, receipt=receipt)
            if draft_entries(draft) != approved.keys():
                msg = "draft inventory differs from the verified bundle"
                raise ValueError(msg)
            if {name: sha256(draft / name) for name in approved} != approved:
                msg = "staged wheel or attestation differs from the verified bundle"
                raise ValueError(msg)
            if draft_entries(draft) != approved.keys():
                msg = "draft inventory differs from the verified bundle"
                raise ValueError(msg)


def fetch_json(url: str) -> dict[str, object]:
    # Callers construct URLs from fixed HTTPS index hosts and validated filenames.
    with urllib.request.urlopen(url, timeout=60) as response:  # noqa: S310 -- fixed HTTPS hosts
        return object_mapping(json.load(response))


def _staged_wheel_digests(directory: Path) -> dict[str, str]:
    wheels = sorted(directory.glob("*.whl"))
    if len(wheels) != len(RELEASE_PLATFORMS):
        msg = f"Expected {len(RELEASE_PLATFORMS)} staged wheels"
        raise ValueError(msg)
    return {wheel.name: sha256(wheel) for wheel in wheels}


def verify_index(  # noqa: PLR0913 -- retry caller owns the digest snapshot
    index: str,
    tag: str,
    commit: str,
    directory: Path,
    *,
    allow_missing: bool = False,
    expected_digests: dict[str, str] | None = None,
) -> bool:
    if re.fullmatch("v" + SEMVER, tag) is None:
        msg = "Expected stable release tag"
        raise ValueError(msg)
    base = INDEXES[index]
    if expected_digests is None:
        expected_digests = {}
    if not allow_missing and not expected_digests:
        # A metadata 404 must leave the first attempt's digests available for retries.
        expected_digests.update(_staged_wheel_digests(directory))
    try:
        data = fetch_json(f"{base}/pypi/hoimin/{tag[1:]}/json")
    except urllib.error.HTTPError as error:
        if allow_missing and error.code == http.HTTPStatus.NOT_FOUND:
            return False
        raise
    if not expected_digests:
        expected_digests.update(_staged_wheel_digests(directory))
    check_inventory(data, expected_digests)
    with tempfile.TemporaryDirectory(prefix="hoimin-pypi-verify-") as temporary:
        root = Path(temporary)
        for name, digest in expected_digests.items():
            verify_index_wheel(
                f"{base}/integrity/hoimin/{tag[1:]}/{name}/provenance",
                commit,
                name,
                data,
                digest=digest,
                root=root,
            )
    return True


def verify_index_wheel(  # noqa: PLR0913 -- index response and expected digest are independent
    provenance_url: str,
    commit: str,
    name: str,
    data: dict[str, object],
    *,
    digest: str,
    root: Path,
) -> None:
    records = data["urls"]
    assert isinstance(records, list)
    record = next(
        object_mapping(item)
        for item in records
        if object_mapping(item)["filename"] == name
    )
    url = record["url"]
    host = (
        "files.pythonhosted.org"
        if provenance_url.startswith(INDEXES["pypi"] + "/")
        else "test-files.pythonhosted.org"
    )
    if not isinstance(url, str) or not url.startswith(f"https://{host}/packages/"):
        msg = "Unexpected index download host"
        raise ValueError(msg)
    downloaded = root / name
    with (
        urllib.request.urlopen(url, timeout=120) as response,  # noqa: S310 -- validated HTTPS index host
        downloaded.open("xb") as target,
    ):
        shutil.copyfileobj(response, target)
    if sha256(downloaded) != digest:
        msg = "Downloaded index wheel differs from GitHub wheel"
        raise ValueError(msg)
    provenance = fetch_json(provenance_url)
    bundles = provenance.get("attestation_bundles")
    if not isinstance(bundles, list) or len(bundles) != 1:
        msg = "Expected exactly one attestation bundle"
        raise ValueError(msg)
    container = object_mapping(bundles[0])
    publisher = GitHubPublisher(repository=REPOSITORY, workflow=WORKFLOW)
    actual_publisher = object_mapping(container["publisher"])
    if (
        actual_publisher.get("kind") != "GitHub"
        or actual_publisher.get("repository") != REPOSITORY
        or actual_publisher.get("workflow") != WORKFLOW
    ):
        msg = "Unexpected index publisher identity"
        raise ValueError(msg)
    values = container.get("attestations")
    if not isinstance(values, list):
        msg = "Missing attestations"
        raise TypeError(msg)
    statements = [object_mapping(value) for value in values]
    statement_types(statements, name, digest)
    for value in statements:
        attestation = Attestation.model_validate(value)
        predicate, _ = attestation.verify(publisher, _release_distribution(downloaded))
        if predicate == SLSA:
            bundle = downloaded.with_suffix(".whl.build.json")
            with bundle.open("x", encoding="utf-8") as destination:
                destination.write(attestation.to_bundle().to_json())
            verify_build(downloaded, bundle, commit)


def verify_with_propagation(
    index: str, tag: str, commit: str, directory: Path, *, allow_missing: bool
) -> bool:
    """Wait only for post-upload 404s; retain every publication verification."""
    deadline = time.monotonic() + PROPAGATION_SECONDS
    attempt = 0
    expected_digests: dict[str, str] = {}
    while True:
        attempt += 1
        try:
            return verify_index(
                index,
                tag,
                commit,
                directory,
                allow_missing=allow_missing,
                expected_digests=expected_digests,
            )
        except urllib.error.HTTPError as error:
            remaining = deadline - time.monotonic()
            if (
                allow_missing
                or error.code != http.HTTPStatus.NOT_FOUND
                or attempt >= PROPAGATION_ATTEMPTS
                or remaining <= 0
            ):
                raise
            delay = min(
                PROPAGATION_INTERVAL * 2 ** (attempt - 1),
                PROPAGATION_MAX_INTERVAL,
                remaining,
            )
            LOGGER.warning(
                "%s %s publication not yet visible (HTTP 404); "
                "retry %d/%d in %.1fs (%.1fs remaining)",
                index,
                tag,
                attempt,
                PROPAGATION_ATTEMPTS - 1,
                delay,
                remaining,
            )
            time.sleep(delay)
            if time.monotonic() >= deadline:
                raise


def check_upload_layout(tag: str, directory: Path) -> list[Path]:
    paths = list(directory.iterdir())
    wheels = {path.name for path in paths if path.name.endswith(".whl")}
    expected = wheels | {name + ".slsa.attestation" for name in wheels}
    if (
        not matches_wheel_inventory(stable_wheel_version(tag), wheels)
        or {path.name for path in paths} != expected
        or any(path.is_symlink() or not path.is_file() for path in paths)
    ):
        msg = "Invalid wheel and attestation inventory"
        raise ValueError(msg)
    return [directory / name for name in sorted(wheels)]


def _verify_staged_build(
    wheel: Path, bundle: Path, commit: str, publisher: GitHubPublisher
) -> None:
    sidecar = wheel.with_suffix(".whl.slsa.attestation")
    with open_release_file(sidecar) as source:
        attestation = Attestation.model_validate_json(source.read())
    statement = statement_of(attestation.model_dump(mode="json"))
    if statement.get("predicateType") != SLSA:
        msg = "Expected an original SLSA build attestation"
        raise ValueError(msg)
    distribution = _release_distribution(wheel)
    if statement.get("subject") != [
        {"name": wheel.name, "digest": {"sha256": distribution.digest}}
    ]:
        msg = "Expected exactly one matching wheel subject"
        raise ValueError(msg)
    with bundle.open("x", encoding="utf-8") as destination:
        destination.write(attestation.to_bundle().to_json())
    verify_build(wheel, bundle, commit)
    attestation.verify(publisher, distribution)


def verify_upload_artifact(tag: str, commit: str, directory: Path) -> None:
    wheels = check_upload_layout(tag, directory)
    publisher = GitHubPublisher(repository=REPOSITORY, workflow=WORKFLOW)
    with tempfile.TemporaryDirectory(prefix="hoimin-pypi-upload-check-") as temporary:
        for wheel in wheels:
            bundle = Path(temporary) / f"{wheel.name}.json"
            try:
                _verify_staged_build(wheel, bundle, commit, publisher)
            except (
                FileExistsError,
                KeyError,
                TypeError,
                ValueError,
                subprocess.CalledProcessError,
            ) as error:
                msg = f"Invalid staged build attestation for {wheel.name}"
                raise ValueError(msg) from error


def stage_release(
    tag: str, commit: str, output: Path, *, expected_manifest_sha256: str | None = None
) -> None:
    with tempfile.TemporaryDirectory(prefix="hoimin-pypi-download-") as temporary:
        assets, metadata = download_release_source(
            REPOSITORY, tag, commit, Path(temporary)
        )
        stage(
            tag,
            commit,
            assets,
            metadata,
            output,
            expected_manifest_sha256=expected_manifest_sha256,
        )


def parse_manifest_sha256(value: str) -> str | None:
    if value and re.fullmatch(r"[a-f0-9]{64}", value) is None:
        msg = "expected a full lowercase SHA-256"
        raise argparse.ArgumentTypeError(msg)
    return value or None


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["stage", "stage-release", "inspect", "verify"])
    parser.add_argument("--tag", required=True)
    parser.add_argument("--commit", required=True)
    parser.add_argument("--directory", type=Path)
    parser.add_argument("--release-json", type=Path)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--index", choices=INDEXES)
    parser.add_argument("--manifest-sha256", type=parse_manifest_sha256)
    args = parser.parse_args()
    manifest_sha256 = args.manifest_sha256
    if manifest_sha256 is not None and args.mode != "stage-release":
        parser.error("--manifest-sha256 requires stage-release")
    if args.mode == "stage-release":
        if args.output is None:
            parser.error("stage-release requires --output")
        stage_release(
            args.tag, args.commit, args.output, expected_manifest_sha256=manifest_sha256
        )
        return
    if args.directory is None:
        parser.error(f"{args.mode} requires --directory")
    if args.mode == "stage":
        if args.output is None or args.release_json is None:
            parser.error("stage requires --output and --release-json")
        stage(args.tag, args.commit, args.directory, args.release_json, args.output)
    else:
        if args.index is None:
            parser.error("inspect/verify require --index")
        published = verify_with_propagation(
            args.index,
            args.tag,
            args.commit,
            args.directory,
            allow_missing=args.mode == "inspect",
        )
        if args.mode == "inspect":
            if not published:
                verify_upload_artifact(args.tag, args.commit, args.directory)
            with Path(os.environ["GITHUB_OUTPUT"]).open(
                "a", encoding="utf-8"
            ) as output:
                output.write(f"published={str(published).lower()}\n")


if __name__ == "__main__":
    main()
