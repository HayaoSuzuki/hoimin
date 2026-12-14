from __future__ import annotations

import hashlib
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import zipfile
from collections.abc import Callable, Generator
from contextlib import ExitStack, contextmanager
from ctypes import CDLL
from errno import EEXIST
from pathlib import Path
from typing import IO, Any, BinaryIO, TypedDict

import pytest
import yaml
from sbom_fixtures import attach_sboms
from test_pypi_artifact_handoff_oracle import UPSTREAM_SOURCES
from test_release import command, release_assets

from tools import pypi_release, pypi_staging, release, release_staging
from tools.directory_lock import DirectoryLease, directory_lock
from tools.release import checksums
from tools.release_staging import (
    DRAFT,
    artifact_directory_lock,
    create_marked_draft,
    directory_stage_path,
)
from tools.sbom import filename as sbom_filename

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/release.yml"
BUILDERS = ("windows-wheel", "linux-wheel", "macos-wheel")
CONSUMERS = ("archive-smoke", "linux-abi", "attest", "publish")
PLATFORMS = dict(
    zip(BUILDERS, ("windows-x86_64", "linux-x86_64", "macos-aarch64"), strict=True)
)
SLOTS = {producer: slot for slot, producer in enumerate((*BUILDERS, "validate"), 1)}
UPLOAD = "actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9"
DOWNLOAD = "actions/download-artifact@9000827ccba6bdab643e8b6fd33ac0654aef8333"
ATTEMPT_SUFFIX = "-${{ github.run_attempt }}"
MISSING = "missing-artifact-id"
INPUT = re.compile(
    r"\$\{\{ needs\.([a-z-]+)\.outputs\.artifact-id \|\| 'missing-artifact-id' \}\}"
)


@pytest.fixture
def release_jobs() -> dict[str, Any]:
    return yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]


def downloads(job: dict[str, Any]) -> list[dict[str, Any]]:
    return [step["with"] for step in job["steps"] if step.get("uses") == DOWNLOAD]


def producers(job: dict[str, Any]) -> list[str]:
    result: list[str] = []
    for inputs in downloads(job):
        expression = inputs["artifact-ids"]
        assert isinstance(expression, str)
        match = INPUT.fullmatch(expression)
        assert match is not None
        producer = match[1]
        path = (
            f"release-archives/{PLATFORMS[producer]}"
            if producer in PLATFORMS
            else "release-archive"
        )
        assert inputs == {
            "artifact-ids": expression,
            "path": path,
            "skip-decompress": True,
        }
        result.append(producer)
    return result


def test_release_jobs_download_artifacts_from_exact_producer_outputs(
    release_jobs: dict[str, Any],
) -> None:
    for name in (*BUILDERS, "validate"):
        job = release_jobs[name]
        upload = next(step for step in job["steps"] if step.get("id") == "upload")
        assert upload["uses"] == UPLOAD
        assert upload["with"]["path"] == "dist/*"
        assert upload["with"]["if-no-files-found"] == "error"
        assert (
            job["outputs"]["artifact-id"] == "${{ steps.upload.outputs.artifact-id }}"
        )
    for name, platform in PLATFORMS.items():
        assert release_jobs[name]["outputs"]["artifact-digest"] == (
            "${{ steps.upload.outputs.artifact-digest }}"
        )
        steps = release_jobs["validate"]["steps"]
        download = next(
            i
            for i, step in enumerate(steps)
            if step.get("with", {}).get("path") == f"release-archives/{platform}"
        )
        assert steps[download]["with"]["skip-decompress"] is True
        verify = steps[download + 1]
        assert verify["env"] == {
            "ARTIFACT_PYTHON": "python",
            "ARTIFACT_DIGEST": f"${{{{ needs.{name}.outputs.artifact-digest }}}}",
            "ARTIFACT_ARCHIVE_DIR": f"release-archives/{platform}",
            "ARTIFACT_OUTPUT_DIR": f"platform-artifacts/{platform}",
        }
        assert verify["run"] == release_jobs["pypi-publish"]["steps"][1]["run"]
    assert producers(release_jobs["validate"]) == list(BUILDERS)
    assert release_jobs["validate"]["outputs"]["artifact-digest"] == (
        "${{ steps.upload.outputs.artifact-digest }}"
    )
    assert release_jobs["validate"]["outputs"]["manifest-sha256"] == (
        "${{ steps.assemble.outputs.manifest-sha256 }}"
    )
    for name in CONSUMERS:
        job = release_jobs[name]
        assert producers(job) == ["validate"]
        steps = job["steps"]
        download = next(
            i for i, step in enumerate(steps) if step.get("uses") == DOWNLOAD
        )
        verify = steps[download + 1]
        assert verify["env"] == {
            "ARTIFACT_PYTHON": "python",
            "ARTIFACT_DIGEST": "${{ needs.validate.outputs.artifact-digest }}",
        }
        assert verify["name"] == "Verify and unpack validated artifact"
        assert verify["run"] == release_jobs["pypi-publish"]["steps"][1]["run"]
        assert "if" not in verify
        assert not verify.get("continue-on-error", False)
        check_index = next(
            i
            for i, step in enumerate(steps)
            if step.get("name") == "Verify unchanged release assets"
        )
        assert download + 1 < check_index
        check = steps[check_index]
        assert check["env"]["VALIDATED_MANIFEST_SHA256"] == (
            "${{ needs.validate.outputs.manifest-sha256 }}"
        )
        assert '--expected-manifest-sha256 "$VALIDATED_MANIFEST_SHA256"' in check["run"]
    for name in (*BUILDERS, "validate", "archive-smoke", "linux-abi", "attest"):
        for step in release_jobs[name]["steps"]:
            if step.get("uses") == UPLOAD:
                settings = step["with"]
                assert settings["name"].endswith(ATTEMPT_SUFFIX)
                assert settings.get("overwrite", False) is False


def cases(mode: str = "internal-fixture", *, kind: str | None = None) -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/release-artifact-handoff.jsonl"
    rows = map(json.loads, corpus.read_text(encoding="utf-8").splitlines())
    return [
        pytest.param(row, id=row["id"])
        for row in rows
        if row["mode"] == mode and row.get("kind") == kind
    ]


type Download = tuple[str, int | None]
type SelectArtifact = Callable[[dict[str, Any], dict[int, str]], Download]


def replay(
    jobs: dict[str, Any], events: list[dict[str, Any]], select: SelectArtifact
) -> list[object]:
    store: dict[int, str] = {}
    receipts: dict[str, tuple[bool, int | None]] = {}
    observations: list[object] = []
    for event in events:
        if event["event"] == "expire":
            del store[event["id"]]
            observations.append(None)
        elif event["event"] == "upload":
            job = event["job"]
            attempt = event["attempt"]
            upload = next(
                step for step in jobs[job]["steps"] if step.get("id") == "upload"
            )
            name = upload["with"]["name"].replace(
                "${{ github.run_attempt }}", str(attempt)
            )
            artifact_id = 10 * attempt + SLOTS[job]
            outcome = "conflict" if name in store.values() else event["reply"]
            if outcome not in {"refused", "conflict"}:
                store[artifact_id] = name
            receipts[job] = (
                outcome in {"acknowledged", "missing_output"},
                artifact_id if outcome == "acknowledged" else None,
            )
            observations.append({"artifact": name, "result": outcome})
        else:
            assert event["event"] == "download"
            job = jobs[event["job"]]
            needed = producers(job)
            assert set(needed) <= set(job["needs"])
            if not all(receipts[producer][0] for producer in needed):
                observations.append(None)
                continue
            selected = []
            for producer, settings in zip(needed, downloads(job), strict=True):
                artifact_id = receipts[producer][1]
                inputs = {
                    **settings,
                    "artifact-ids": MISSING
                    if artifact_id is None
                    else str(artifact_id),
                }
                outcome, received_id = select(inputs, store)
                selected.append([outcome, received_id])
                if outcome != "downloaded":
                    break
            observations.append(selected)
    return observations


def local_selection(inputs: dict[str, Any], store: dict[int, str]) -> Download:
    value = inputs["artifact-ids"]
    if value == MISSING:
        return "missing_output", None
    artifact_id = int(value)
    return ("downloaded" if artifact_id in store else "not_found"), artifact_id


@pytest.mark.parametrize("case", cases())
def test_release_artifact_receipts_match_lean(
    case: dict[str, Any], release_jobs: dict[str, Any]
) -> None:
    assert case["schema"] == 1
    assert case["mode"] == "internal-fixture"
    assert replay(release_jobs, case["events"], local_selection) == case["expected"]


@pytest.fixture
def action_source() -> Path:
    configured = os.environ.get("HOIMIN_ARTIFACT_REPLAY_ROOT", "")
    if not configured:
        pytest.skip("pinned download action required for the upstream replay")
    upstream = Path(configured).resolve()
    for filename, digest in UPSTREAM_SOURCES.items():
        assert hashlib.sha256((upstream / filename).read_bytes()).hexdigest() == digest
    return upstream


def pinned_selection(
    upstream: Path, inputs: dict[str, Any], store: dict[int, str], tmp_path: Path
) -> dict[str, Any]:
    plan = tmp_path / "artifact-inputs.json"
    plan.write_text(
        json.dumps(
            {
                # The runner exposes Boolean action inputs as lowercase strings.
                "inputs": {
                    key: str(value).lower() if isinstance(value, bool) else value
                    for key, value in inputs.items()
                },
                "artifacts": [
                    {"id": artifact_id, "name": name}
                    for artifact_id, name in store.items()
                ],
            }
        ),
        encoding="utf-8",
    )
    result = command(
        "node",
        str(ROOT / "tests/fixtures/release-artifact-selection-replay.mts"),
        str(upstream),
        str(plan),
        cwd=tmp_path,
    )
    assert result.returncode == 0, result.stderr
    return json.loads(result.stdout)


@pytest.mark.parametrize("case", cases())
def test_pinned_release_artifact_selection_matches_lean(
    case: dict[str, Any],
    release_jobs: dict[str, Any],
    action_source: Path,
    tmp_path: Path,
) -> None:
    def select(inputs: dict[str, Any], store: dict[int, str]) -> Download:
        observed = pinned_selection(action_source, inputs, store, tmp_path)
        argument = inputs["artifact-ids"]
        if argument == MISSING:
            assert observed["requested"] == []
            assert "Invalid artifact ID" in observed["failure"]
            return "missing_output", None
        requested_id = int(argument)
        if failure := observed.get("failure"):
            assert observed["requested"] == []
            assert "None of the provided artifact IDs were found" in failure
            return "not_found", requested_id
        assert observed["requested"] == [requested_id]
        assert not observed["warnings"]
        return "downloaded", requested_id

    assert replay(release_jobs, case["events"], select) == case["expected"]


def test_pinned_multi_id_download_can_omit_a_required_platform(
    action_source: Path, tmp_path: Path
) -> None:
    observed = pinned_selection(
        action_source,
        {"artifact-ids": "11,22,13", "merge-multiple": "true", "path": "dist"},
        {11: "release-windows-x86_64-1", 13: "release-macos-aarch64-1"},
        tmp_path,
    )
    assert observed == {
        "requested": [11, 13],
        "warnings": ["Could not find the following artifact IDs: 22"],
    }


def pypi_receipt_cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/pypi-artifact-handoff.jsonl"
    rows = map(json.loads, corpus.read_text(encoding="utf-8").splitlines())
    return [
        pytest.param(row, id=row["id"])
        for row in rows
        if row["mode"] == "artifact-receipt"
    ]


def pypi_reads(
    release_jobs: dict[str, Any], case: dict[str, Any]
) -> list[tuple[dict[str, Any], dict[int, str], dict[str, Any]]]:
    assert case["schema"] == 1
    reads = []
    for index in ("testpypi", "pypi"):
        for job, available, expected in (
            (index + "-inspect", "before", "inspection"),
            (index + "-publish", "after", "publication"),
            (index, "after", "publication"),
        ):
            assert producers(release_jobs[job]) == ["pypi-prepare"]
            (inputs,) = downloads(release_jobs[job])
            value = case["receipt"]
            resolved = {
                **inputs,
                "artifact-ids": MISSING if value is None else str(value),
            }
            store = {item["id"]: item["name"] for item in case[available]}
            reads.append((resolved, store, case[expected]))
    return reads


@pytest.mark.parametrize("case", pypi_receipt_cases())
def test_pypi_artifact_receipts_match_lean(
    case: dict[str, Any], release_jobs: dict[str, Any]
) -> None:
    for inputs, store, expected in pypi_reads(release_jobs, case):
        status, selected = local_selection(inputs, store)
        assert {
            "status": status,
            "requested": [selected] if status == "downloaded" else [],
        } == expected


def observe_pinned_selection(observed: dict[str, Any]) -> dict[str, Any]:
    status = "downloaded"
    if failure := observed.get("failure"):
        if "Invalid artifact ID" in failure:
            status = "missing_output"
        elif "None of the provided artifact IDs" in failure or "not found" in failure:
            status = "not_found"
        else:
            pytest.fail(failure)
    assert not observed["warnings"]
    return {"status": status, "requested": observed["requested"]}


@pytest.mark.parametrize("case", pypi_receipt_cases())
def test_pinned_pypi_artifact_receipts_match_lean(
    case: dict[str, Any],
    release_jobs: dict[str, Any],
    action_source: Path,
    tmp_path: Path,
) -> None:
    for inputs, store, expected in pypi_reads(release_jobs, case):
        observed = pinned_selection(action_source, inputs, store, tmp_path)
        assert observe_pinned_selection(observed) == expected

    after = {item["id"]: item["name"] for item in case["after"]}
    by_name = {"name": case["name"], "path": "dist"}
    observed = pinned_selection(action_source, by_name, after, tmp_path)
    assert observe_pinned_selection(observed) == case["by_name_after"]


class ReceiptCase(TypedDict):
    receipt: str | None
    downloaded: str | None
    expected: str
    checksums_only: str


def release_zip(source: Path, output: Path) -> None:
    with zipfile.ZipFile(output, "w", compression=zipfile.ZIP_DEFLATED) as bundle:
        for file in sorted(source.iterdir()):
            bundle.write(file, file.name)


def make_release_zip_variants(
    directory: Path, version: str, commit: str
) -> dict[str, Path]:
    paths = {}
    for variant in ("validated", "consistent"):
        source = directory / variant
        source.mkdir()
        assets = release_assets(source)
        if variant == "consistent":
            assets[0].write_bytes(b"different standalone archive")
        attach_sboms(assets)
        checksums(source, version, commit, verify=False)
        paths[variant] = directory / f"{variant}.zip"
        release_zip(source, paths[variant])

    consistent = directory / "consistent"
    (consistent / "SHA256SUMS").write_bytes(
        (directory / "validated" / "SHA256SUMS").read_bytes()
    )
    paths["stale"] = directory / "stale.zip"
    release_zip(consistent, paths["stale"])
    return paths


@pytest.mark.parametrize("case", cases("validated-archive-digest"))
def test_release_archive_digest_and_checksums_match_lean(
    case: ReceiptCase,
    release_jobs: dict[str, Any],
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    version, commit = "1.2.3", "a" * 40
    paths = make_release_zip_variants(tmp_path, version, commit)

    downloaded = case["downloaded"]
    if downloaded is not None:
        target = tmp_path / "checksums-only"
        with zipfile.ZipFile(paths[downloaded]) as archive:
            archive.extractall(target)
        if case["checksums_only"] == "accepted":
            checksums(target, version, commit, verify=True)
        else:
            with pytest.raises(ValueError, match="SHA256SUMS does not match"):
                checksums(target, version, commit, verify=True)
    else:
        assert case["checksums_only"] == "missing_archive"

    receipt = case["receipt"]
    monkeypatch.setenv("ARTIFACT_PYTHON", sys.executable)
    monkeypatch.setenv(
        "ARTIFACT_DIGEST",
        hashlib.sha256(paths[receipt].read_bytes()).hexdigest()
        if receipt is not None
        else "",
    )
    for consumer in CONSUMERS:
        job_dir = tmp_path / consumer
        (job_dir / "release-archive").mkdir(parents=True)
        if downloaded is not None:
            (job_dir / "release-archive" / "artifact").write_bytes(
                paths[downloaded].read_bytes()
            )
        step = next(
            step
            for step in release_jobs[consumer]["steps"]
            if step.get("name") == "Verify and unpack validated artifact"
        )
        result = command("bash", "-e", "-c", step["run"], cwd=job_dir)
        if case["expected"] == "accepted":
            assert result.returncode == 0, result.stderr
            checksums(job_dir / "dist", version, commit, verify=True)
        else:
            assert result.returncode != 0
            assert not (job_dir / "dist").exists()
            diagnostic = {
                "digest_error": "digest differs from the upload receipt",
                "missing_archive": "Expected exactly one regular release artifact",
            }[case["expected"]]
            assert diagnostic in result.stderr


def run_release_workflow_step(
    script: str, directory: Path
) -> subprocess.CompletedProcess[str]:
    # Keep GitHub's shell command and substitute only the local uv environment.
    uv = f'uv() {{ shift 4; {shlex.quote(sys.executable)} "$@"; }}'
    return command(
        "bash", "-e", "-o", "pipefail", "-c", uv + "\n" + script, cwd=directory
    )


class ManifestHandoffCase(TypedDict):
    manifest_receipt: str
    archive_receipt: str | None
    downloaded: str | None
    after_unpack: str | None
    expected: str


@pytest.mark.skipif(os.name != "posix", reason="release workflow shell replay")
@pytest.mark.parametrize("case", cases("validation-manifest-handoff"))
def test_consumer_manifest_must_match_validation_receipt(
    case: ManifestHandoffCase,
    release_jobs: dict[str, Any],
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    version, commit = "1.2.3", "a" * 40
    paths = make_release_zip_variants(tmp_path, version, commit)
    zip_receipt = case["archive_receipt"]
    receipt_bytes = paths[zip_receipt].read_bytes() if zip_receipt is not None else b""
    manifest_receipt = case["manifest_receipt"]
    if manifest_receipt == "missing":
        expected_sha256 = ""
    elif manifest_receipt == "malformed":
        expected_sha256 = "invalid-manifest-sha256"
    else:
        with zipfile.ZipFile(paths[manifest_receipt]) as archive:
            expected_sha256 = hashlib.sha256(archive.read("SHA256SUMS")).hexdigest()
    monkeypatch.setenv("ARTIFACT_PYTHON", sys.executable)
    monkeypatch.setenv("ARTIFACT_DIGEST", hashlib.sha256(receipt_bytes).hexdigest())
    monkeypatch.setenv("VALIDATED_MANIFEST_SHA256", expected_sha256)
    monkeypatch.setenv("VERSION", version)
    monkeypatch.setenv("COMMIT", commit)

    for consumer in CONSUMERS:
        monkeypatch.setenv("GITHUB_OUTPUT", str(tmp_path / consumer / "outputs"))
        verify_manifest_handoff(
            consumer,
            release_jobs[consumer]["steps"],
            paths,
            case,
            tmp_path,
        )


def verify_manifest_handoff(
    consumer: str,
    steps: list[dict[str, Any]],
    paths: dict[str, Path],
    case: ManifestHandoffCase,
    root: Path,
) -> None:
    work = root / consumer
    downloaded = work / "release-archive"
    downloaded.mkdir(parents=True)
    if case["downloaded"] is not None:
        shutil.copyfile(paths[case["downloaded"]], downloaded / "verified.zip")
    (work / "tools").symlink_to(ROOT / "tools", target_is_directory=True)
    output = work / "outputs"
    extract = next(
        step
        for step in steps
        if step.get("name") == "Verify and unpack validated artifact"
    )
    result = run_release_workflow_step(extract["run"], work)
    dist = work / "dist"
    expected = case["expected"]
    if expected in {"archive_mismatch", "missing_archive"}:
        assert result.returncode != 0, consumer
        assert not dist.exists()
        return

    assert result.returncode == 0, result.stderr
    replacement = case["after_unpack"]
    if replacement is not None:
        with zipfile.ZipFile(paths[replacement]) as archive:
            archive.extractall(dist)

    verify = next(
        step for step in steps if step.get("name") == "Verify unchanged release assets"
    )
    result = run_release_workflow_step(verify["run"], work)
    if expected == "accepted":
        assert result.returncode == 0, result.stderr
        manifest = (dist / "SHA256SUMS").read_bytes()
        if consumer == "attest":
            assert (
                f"{hashlib.sha256(manifest).hexdigest()}  SHA256SUMS"
                in output.read_text()
            )
        elif consumer == "publish":
            assert (work / "verified-release.SHA256SUMS").read_bytes() == manifest
    else:
        assert result.returncode != 0, consumer
        assert {
            "invalid_receipt": "expected a full lowercase manifest SHA-256",
            "checksum_mismatch": "SHA256SUMS does not match",
            "manifest_mismatch": "SHA256SUMS differs from the validation job",
        }[expected] in result.stderr
        for path in (output, work / "verified-release.SHA256SUMS"):
            assert not path.exists() or not path.read_bytes()


class PlatformArchive(TypedDict):
    files: list[str]
    digest: str


class AssemblyCase(TypedDict):
    archives: dict[str, PlatformArchive]
    checksums_valid: bool
    expected: str
    flat_copy_would_pass: bool


@pytest.fixture
def platform_files(tmp_path: Path) -> dict[str, Path]:
    source = tmp_path / "fixture-assets"
    source.mkdir()
    assets = release_assets(source)
    attach_sboms(assets)
    files = {}
    for index, (producer, platform) in enumerate(PLATFORMS.items()):
        files[f"{producer}:standalone"] = assets[index]
        files[f"{producer}:wheel"] = assets[index + len(PLATFORMS)]
        for kind in ("standalone", "wheel"):
            files[f"{producer}:{kind}-sbom"] = source / sbom_filename(
                "1.2.3", platform, kind
            )
    return files


def stage_platform_archive(
    raw: Path, observed: PlatformArchive, files: dict[str, Path]
) -> str:
    raw.parent.mkdir(parents=True)
    with zipfile.ZipFile(raw, "w") as bundle:
        for reference in observed["files"]:
            path = files[reference]
            if path.name in bundle.namelist():
                with pytest.warns(UserWarning, match="Duplicate name"):
                    bundle.write(path, path.name)
            else:
                bundle.write(path, path.name)
    return {
        "match": hashlib.sha256(raw.read_bytes()).hexdigest(),
        "mismatch": "0" * 64,
        "missing": "",
    }[observed["digest"]]


@pytest.mark.parametrize("case", cases("platform-assembly"))
def test_platform_artifacts_assemble_only_after_all_checks(
    case: AssemblyCase,
    release_jobs: dict[str, Any],
    tmp_path: Path,
    platform_files: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    version, commit = "1.2.3", "a" * 40
    if not case["checksums_valid"]:
        platform_files["windows-wheel:standalone"].write_bytes(
            b"changed after SBOM generation"
        )

    steps = release_jobs["validate"]["steps"]
    flat = tmp_path / "old-shared-dist"
    verification = []
    for producer in producers(release_jobs["validate"]):
        platform = PLATFORMS[producer]
        step = next(
            step
            for step in steps
            if step.get("name") == f"Verify and unpack {platform} artifact"
        )
        raw = tmp_path / step["env"]["ARTIFACT_ARCHIVE_DIR"] / "artifact"
        digest = stage_platform_archive(raw, case["archives"][producer], platform_files)
        with zipfile.ZipFile(raw) as bundle:
            bundle.extractall(flat)
        verification.append((step, digest))

    if case["flat_copy_would_pass"]:
        checksums(flat, version, commit)
    else:
        with pytest.raises(
            ValueError,
            match=r"unexpected release assets|SBOM metadata/artifact mismatch",
        ):
            checksums(flat, version, commit)

    destination = tmp_path / "dist"
    for step, digest in verification:
        for name, value in step["env"].items():
            monkeypatch.setenv(
                name,
                {"ARTIFACT_PYTHON": sys.executable, "ARTIFACT_DIGEST": digest}.get(
                    name, value
                ),
            )
        result = command("bash", "-e", "-c", step["run"], cwd=tmp_path)
        if result.returncode != 0:
            assert case["expected"] == "rejected_zip"
            assert not destination.exists()
            return

    assembly = next(
        step
        for step in steps
        if step.get("name") == "Require all platforms and write checksums"
    )
    assert assembly["id"] == "assemble"
    monkeypatch.setenv("VERSION", version)
    monkeypatch.setenv("COMMIT", commit)
    outputs = tmp_path / "validation-outputs"
    monkeypatch.setenv("GITHUB_OUTPUT", str(outputs))
    (tmp_path / "tools").symlink_to(ROOT / "tools", target_is_directory=True)
    result = run_release_workflow_step(assembly["run"], tmp_path)
    if case["expected"] == "assembled":
        assert result.returncode == 0, result.stderr
        manifest = checksums(destination, version, commit, verify=True)
        assert (
            outputs.read_text()
            == f"manifest-sha256={hashlib.sha256(manifest).hexdigest()}\n"
        )
    else:
        assert result.returncode != 0
        assert not outputs.exists()
        assert case["expected"] in {"rejected_inventory", "rejected_checksums"}
        assert not destination.exists()
        if case["expected"] == "rejected_checksums":
            assert "SBOM metadata/artifact mismatch" in result.stderr
        else:
            assert "expected exactly one wheel" in result.stderr or (
                "unexpected release assets for" in result.stderr
            )
    assert not list(tmp_path.glob(".release-assembly-*"))


@pytest.fixture
def isolated_builds(tmp_path: Path, platform_files: dict[str, Path]) -> Path:
    source = tmp_path / "verified-platforms"
    for key, file in platform_files.items():
        producer, _kind = key.split(":")
        directory = source / PLATFORMS[producer]
        directory.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(file, directory / file.name)
    return source


class AssemblyInputCase(TypedDict):
    id: str
    accepted: bool


@pytest.mark.parametrize("case", cases("platform-assembly-input"))
def test_assembly_opens_the_inspected_input(
    isolated_builds: Path,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    case: AssemblyInputCase,
) -> None:
    source = min(isolated_builds.rglob("*.whl"))
    output = tmp_path / "dist"
    lstat = Path.lstat
    inspected = False

    def inspect(path: Path) -> os.stat_result:
        nonlocal inspected
        info = lstat(path)
        if path == source and not inspected:
            inspected = True
            if case["id"] != "unchanged":
                previous = source.rename(tmp_path / "original.whl")
                if case["id"] == "replacement":
                    shutil.copyfile(previous, source)
                elif case["id"] == "directory":
                    source.mkdir()
        return info

    monkeypatch.setattr(Path, "lstat", inspect)
    if case["accepted"]:
        result = release.assemble_platform_artifacts(
            isolated_builds, output, "1.2.3", "a" * 40
        )
        assert (output / "SHA256SUMS").read_bytes() == result
    else:
        with pytest.raises((OSError, ValueError)):
            release.assemble_platform_artifacts(
                isolated_builds, output, "1.2.3", "a" * 40
            )
        assert not output.exists()
    assert inspected
    assert not list(tmp_path.glob(".release-assembly-*"))


class AssemblyOwnershipCase(TypedDict):
    id: str
    accepted: bool
    reclaimable: bool


@pytest.mark.parametrize("case", cases("platform-assembly-ownership"))
def test_assembly_preserves_directory_ownership(
    isolated_builds: Path,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    case: AssemblyOwnershipCase,
) -> None:
    output = tmp_path / "dist"
    stage = directory_stage_path(output, release.ASSEMBLY_STAGE_PREFIX)
    unrelated = tmp_path / "unrelated"
    unrelated.mkdir()
    filename = "hoimin-v1.2.3-windows-x86_64.zip"
    (unrelated / filename).write_bytes(b"independent output")
    install = release.install_new_directory

    def install_at_cut(
        source: Path,
        destination: Path,
        *,
        expected_source: os.stat_result,
        expected_stage: os.stat_result,
        parent_fd: int | None,
    ) -> None:
        if case["id"] == "before-rename":
            source.rename(tmp_path / "validated")
            unrelated.rename(source)
        install(
            source,
            destination,
            expected_source=expected_source,
            expected_stage=expected_stage,
            parent_fd=parent_fd,
        )
        if case["id"] == "after-rename":
            destination.rename(tmp_path / "validated")
            unrelated.rename(destination)

    monkeypatch.setattr(release, "install_new_directory", install_at_cut)
    if case["accepted"]:
        manifest = release.assemble_platform_artifacts(
            isolated_builds, output, "1.2.3", "a" * 40
        )
        assert manifest == (output / "SHA256SUMS").read_bytes()
        assert not stage.exists()
    else:
        with pytest.raises(ValueError, match="directory changed"):
            release.assemble_platform_artifacts(
                isolated_builds, output, "1.2.3", "a" * 40
            )
        if case["reclaimable"]:
            assert not stage.exists()
            assert (output / filename).read_bytes() == b"independent output"
        else:
            assert not output.exists()
            monkeypatch.setattr(release, "install_new_directory", install)
            with pytest.raises(ValueError, match="directory changed"):
                release.assemble_platform_artifacts(
                    isolated_builds, output, "1.2.3", "a" * 40
                )
            assert (stage / DRAFT / filename).read_bytes() == b"independent output"
        checksums(tmp_path / "validated", "1.2.3", "a" * 40, verify=True)


class AssemblyCopyCase(TypedDict):
    id: str
    wrote_owned: bool
    wrote_replacement: bool


@pytest.mark.skipif(os.name != "posix", reason="POSIX directory descriptor cut")
@pytest.mark.parametrize("case", cases("platform-assembly-copy"))
def test_assembly_copy_stays_in_its_owned_directory(
    isolated_builds: Path,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    case: AssemblyCopyCase,
) -> None:
    output = tmp_path / "dist"
    stage = directory_stage_path(output, release.ASSEMBLY_STAGE_PREFIX)
    draft = stage / DRAFT
    moved = tmp_path / "original-draft"
    open_path = Path.open
    open_fd = os.open

    def move_draft() -> None:
        if not moved.exists():
            draft.rename(moved)
            draft.mkdir()

    def open_by_name(  # noqa: PLR0913, PLR0917 -- Preserve Path.open's signature.
        path: Path,
        mode: str = "r",
        buffering: int = -1,
        encoding: str | None = None,
        errors: str | None = None,
        newline: str | None = None,
    ) -> IO[Any]:
        if mode == "xb" and path.parent == draft:
            move_draft()
        return open_path(path, mode, buffering, encoding, errors, newline)

    def open_relative(
        path: str | bytes | os.PathLike[str] | os.PathLike[bytes],
        flags: int,
        mode: int = 0o777,
        *,
        dir_fd: int | None = None,
    ) -> int:
        before_open = case["id"] == "before-open" and path == draft
        after_open = (
            case["id"] == "after-open"
            and dir_fd is not None
            and bool(flags & os.O_EXCL)
            and path != release.ASSEMBLY_STAGE_MARKER
        )
        if before_open or after_open:
            move_draft()
        return open_fd(path, flags, mode, dir_fd=dir_fd)

    monkeypatch.setattr(Path, "open", open_by_name)
    monkeypatch.setattr(os, "open", open_relative)
    with pytest.raises(ValueError, match="directory changed"):
        release.assemble_platform_artifacts(isolated_builds, output, "1.2.3", "a" * 40)

    assert not output.exists()
    copied = list(moved.iterdir())
    assert bool(copied) == case["wrote_owned"]
    if case["wrote_owned"]:
        (result,) = copied
        (original,) = isolated_builds.glob(f"*/{result.name}")
        assert result.read_bytes() == original.read_bytes()
    assert bool(list(draft.iterdir())) == case["wrote_replacement"]


@pytest.mark.parametrize("case", cases("platform-assembly-manifest-output"))
def test_assembly_writes_manifest_only_to_owned_directory(
    isolated_builds: Path,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    case: AssemblyCopyCase,
) -> None:
    output = tmp_path / "dist"
    draft = directory_stage_path(output, release.ASSEMBLY_STAGE_PREFIX) / DRAFT
    moved = tmp_path / "validated"
    last = max(path.name for path in isolated_builds.glob("*/*"))
    hash_asset = release.hash_release_asset

    def hash_at_cut(path: Path, *, directory_fd: int | None = None) -> str:
        digest = hash_asset(path, directory_fd=directory_fd)
        if path == draft / last:
            draft.rename(moved)
            shutil.copytree(moved, draft)
        return digest

    monkeypatch.setattr(release, "hash_release_asset", hash_at_cut)
    with pytest.raises(ValueError, match="directory changed"):
        release.assemble_platform_artifacts(isolated_builds, output, "1.2.3", "a" * 40)

    assert not output.exists()
    assert moved.is_dir()
    assert (moved / "SHA256SUMS").is_file() == case["wrote_owned"]
    assert (draft / "SHA256SUMS").is_file() == case["wrote_replacement"]


class AssemblyChecksumCase(TypedDict):
    id: str
    uses_owned_assets: bool


@pytest.mark.skipif(os.name != "posix", reason="POSIX permits moving an open directory")
@pytest.mark.parametrize("case", cases("platform-assembly-checksum-read"))
def test_assembly_checksums_follow_the_opened_draft(
    isolated_builds: Path,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    case: AssemblyChecksumCase,
) -> None:
    output = tmp_path / "dist"
    draft = directory_stage_path(output, release.ASSEMBLY_STAGE_PREFIX) / DRAFT
    original = tmp_path / "original"
    alternate = tmp_path / "alternate"
    platform = PLATFORMS["windows-wheel"]
    asset_name = next((isolated_builds / platform).glob("*.zip")).name
    checksum_contents = release.checksum_contents

    def checksums_at_cut(
        directory: Path, version: str, commit: str, **options: int | None
    ) -> bytes:
        if directory != draft:
            return checksum_contents(directory, version, commit, **options)
        shutil.copytree(draft, alternate)
        asset = alternate / asset_name
        asset.write_bytes(b"other release bytes")
        report = alternate / sbom_filename(version, platform, "standalone")
        description = json.loads(report.read_text(encoding="utf-8"))
        for prop in description["metadata"]["properties"]:
            if prop["name"] == "hoimin:artifact:sha256":
                prop["value"] = hashlib.sha256(asset.read_bytes()).hexdigest()
        report.write_text(json.dumps(description), encoding="utf-8")
        draft.rename(original)
        alternate.rename(draft)
        try:
            return checksum_contents(directory, version, commit, **options)
        finally:
            draft.rename(alternate)
            original.rename(draft)

    monkeypatch.setattr(release, "checksum_contents", checksums_at_cut)
    content = release.assemble_platform_artifacts(
        isolated_builds, output, "1.2.3", "a" * 40
    )
    approved_digest = hashlib.sha256((output / asset_name).read_bytes()).hexdigest()
    uses_owned_assets = f"{approved_digest}  {asset_name}\n".encode() in content
    assert uses_owned_assets == case["uses_owned_assets"]
    assert checksums(output, "1.2.3", "a" * 40, verify=True) == content


def test_assembly_receipt_keeps_the_manifest_selected_inside_the_transaction(
    isolated_builds: Path,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    output = tmp_path / "dist"
    approved = []
    install = release.install_new_directory

    def install_then_change_manifest(
        source: Path,
        destination: Path,
        *,
        expected_source: os.stat_result,
        expected_stage: os.stat_result,
        parent_fd: int | None,
    ) -> None:
        approved.append((source / "SHA256SUMS").read_bytes())
        install(
            source,
            destination,
            expected_source=expected_source,
            expected_stage=expected_stage,
            parent_fd=parent_fd,
        )
        (destination / "SHA256SUMS").write_bytes(b"replacement after installation\n")

    monkeypatch.setattr(release, "install_new_directory", install_then_change_manifest)
    monkeypatch.setattr(
        sys,
        "argv",
        [
            "release.py",
            "assemble",
            "--platform-artifacts",
            str(isolated_builds),
            "--directory",
            str(output),
            "--version",
            "1.2.3",
            "--commit",
            "a" * 40,
            "--print-manifest-sha256",
        ],
    )
    release.main()

    (manifest,) = approved
    assert capsys.readouterr().out == f"{hashlib.sha256(manifest).hexdigest()}\n"


class RecoveryCase(TypedDict):
    cut: str
    stage_after_exit: str
    published_after_exit: bool
    published_after_retry: bool
    retry_allowed: bool
    stage_reclaimed: bool


@pytest.mark.parametrize("case", cases("platform-assembly-recovery"))
def test_release_assembly_process_exit_matches_lean(
    isolated_builds: Path, tmp_path: Path, case: RecoveryCase
) -> None:
    output = tmp_path / "dist"
    child = command(
        sys.executable,
        "-c",
        """\
import os
import sys
from contextlib import contextmanager
from pathlib import Path
from unittest.mock import patch

from tools import release, release_staging
from tools.release_staging import DRAFT

cut = sys.argv[3]
copy = release.shutil.copyfileobj
open_child_file = release_staging._open_exclusive_child
install = release.install_new_directory
cleanup = release.clear_staged_files
open_child = release.open_draft_child

def mark_or_exit(path, mode, directory_fd):
    if (
        cut == "before-marker"
        and mode == "xb"
        and path.name == release.ASSEMBLY_STAGE_MARKER
    ):
        os._exit(74)
    return open_child_file(path, mode, directory_fd)

def interrupted_copy(source, destination):
    if cut == "during-copy":
        destination.write(source.read(3))
        destination.flush()
        os._exit(74)
    return copy(source, destination)

@contextmanager
def checksum_or_exit(path, receipt, **kwargs):
    with open_child(path, receipt, **kwargs) as child:
        if cut == "during-checksum" and path.name == release.CHECKSUM_NAME:
            child.write(b"partial")
            child.flush()
            os._exit(74)
        yield child

def install_or_exit(source, output, **options):
    if cut == "during-cleanup":
        raise OSError("controlled installation failure")
    if cut == "before-install":
        os._exit(74)
    install(source, output, **options)
    if cut == "after-install":
        os._exit(74)

def cleanup_or_exit(directory, filenames, **kwargs):
    if cut == "during-cleanup" and directory.name == DRAFT:
        (directory / filenames[0]).unlink()
        os._exit(74)
    return cleanup(directory, filenames, **kwargs)

with (
    patch.object(release_staging, "_open_exclusive_child", side_effect=mark_or_exit),
    patch.object(release.shutil, "copyfileobj", side_effect=interrupted_copy),
    patch.object(release, "open_draft_child", side_effect=checksum_or_exit),
    patch.object(release, "install_new_directory", side_effect=install_or_exit),
    patch.object(release, "clear_staged_files", side_effect=cleanup_or_exit),
):
    source, output = sys.argv[1:3]
    with patch.object(sys, "argv", [
        "release.py", "assemble", "--platform-artifacts", source,
        "--directory", output, "--version", "1.2.3", "--commit", "a" * 40,
        "--print-manifest-sha256",
    ]):
        release.main()
""",
        str(isolated_builds),
        str(output),
        case["cut"],
        cwd=ROOT,
    )
    assert child.returncode == 74, child.stderr
    assert child.stdout == ""
    abandoned = directory_stage_path(output, release.ASSEMBLY_STAGE_PREFIX)
    draft = abandoned / DRAFT
    entries = {entry.name for entry in abandoned.iterdir()}
    expected_stage = case["stage_after_exit"]
    if expected_stage == "empty":
        assert not entries
    elif expected_stage == "marked":
        assert entries == {release.ASSEMBLY_STAGE_MARKER}
    else:
        assert entries == {release.ASSEMBLY_STAGE_MARKER, DRAFT}
        if expected_stage == "checksum_draft":
            assert (draft / release.CHECKSUM_NAME).read_bytes() == b"partial"
        elif expected_stage == "ready":
            checksums(draft, "1.2.3", "a" * 40, verify=True)

    assert output.exists() == case["published_after_exit"]
    if case["retry_allowed"]:
        release.assemble_platform_artifacts(isolated_builds, output, "1.2.3", "a" * 40)
    else:
        assert output.is_dir()
        existing = output.stat()
        with pytest.raises(FileExistsError):
            release.assemble_platform_artifacts(
                isolated_builds, output, "1.2.3", "a" * 40
            )
        assert os.path.samestat(existing, output.stat())

    assert output.exists() == case["published_after_retry"]
    assert (not abandoned.exists()) == case["stage_reclaimed"]
    checksums(output, "1.2.3", "a" * 40, verify=True)


class LegacyAttempt(TypedDict):
    cut: str
    expected: dict[str, str]


class LegacyCase(TypedDict):
    schema: int
    layout: str
    bad_outer: bool
    occupied: bool
    attempts: list[LegacyAttempt]


def make_legacy_stage(stage: Path, case: LegacyCase) -> None:
    draft = stage / DRAFT
    inner = draft / release.CHECKSUM_STAGE
    inner.mkdir(parents=True)
    (stage / release.ASSEMBLY_STAGE_MARKER).touch()
    (draft / "hoimin-v1.2.3-windows-x86_64.zip").write_bytes(b"old asset")
    if case["bad_outer"]:
        (draft / "notes.txt").write_bytes(b"foreign")
    layout = case["layout"]
    marker = inner / release.CHECKSUM_STAGE_MARKER
    payload = inner / release.CHECKSUM_NAME
    if layout not in {"empty", "unmarked"}:
        marker.write_bytes(b"bad" if layout == "nonempty_marker" else b"")
    if layout == "payload_directory":
        payload.mkdir()
    elif layout not in {"empty", "marker"}:
        payload.write_bytes(b"partial")
    if layout == "extra":
        (inner / "notes.txt").write_bytes(b"foreign")
    if layout in {"linked_marker", "linked_payload"}:
        (stage.parent / "peer").hardlink_to(
            marker if layout == "linked_marker" else payload
        )


def legacy_attempt(source: Path, output: Path, cut: str) -> str:
    if cut != "none":
        child = command(
            sys.executable,
            "-c",
            """\
import os
import sys
from pathlib import Path
from tools import release

target = {"payload": release.CHECKSUM_NAME, "marker": release.CHECKSUM_STAGE_MARKER,
          "directory": release.CHECKSUM_STAGE}[sys.argv[3]]
operation = "rmdir" if sys.argv[3] == "directory" else "unlink"
remove = getattr(os, operation)

def exit_after_removal(path, **kwargs):
    remove(path, **kwargs)
    if Path(path).name == target:
        os._exit(74)

setattr(os, operation, exit_after_removal)
source, output = map(Path, sys.argv[1:3])
release.assemble_platform_artifacts(source, output, "1.2.3", "a" * 40)
""",
            str(source),
            str(output),
            cut,
            cwd=ROOT,
        )
        assert child.returncode == 74, child.stderr
        return "interrupted"
    try:
        release.assemble_platform_artifacts(source, output, "1.2.3", "a" * 40)
    except FileExistsError as error:
        if error.errno != EEXIST or error.filename != str(output):
            raise
        return "occupied"
    except ValueError as error:
        for message, label in (
            ("unexpected release assembly staging entry at ", "bad_outer"),
            ("missing checksum staging marker at ", "missing_marker"),
            ("unexpected checksum staging entry at ", "bad_entry"),
        ):
            if str(error).startswith(message):
                return label
        raise
    return "assembled"


def legacy_remainder(stage: Path, original: StageSnapshot) -> str:
    if not os.path.lexists(stage):
        return "cleared"
    current = stage_snapshot(stage)
    # Every surviving entry must have its original identity and contents.
    assert current.items() <= original.items()
    removed = original.keys() - current.keys()
    inner = stage / DRAFT / release.CHECKSUM_STAGE
    payload = inner / release.CHECKSUM_NAME
    marker = inner / release.CHECKSUM_STAGE_MARKER
    return {
        frozenset(): "original",
        frozenset({payload}): "marker",
        frozenset({payload, marker}): "empty",
        frozenset({payload, marker, inner}): "absent",
    }[frozenset(removed)]


@pytest.mark.parametrize(
    "case", cases("strict", kind="legacy-checksum") + cases(kind="legacy-checksum")
)
def test_legacy_checksum_retry_matches_lean(
    isolated_builds: Path, tmp_path: Path, case: LegacyCase
) -> None:
    assert case["schema"] == 1
    output = tmp_path / "dist"
    stage = directory_stage_path(output, release.ASSEMBLY_STAGE_PREFIX)
    make_legacy_stage(stage, case)
    original = stage_snapshot(stage)
    winner = prepare_assembly_output(output, occupied=case["occupied"])
    for attempt in case["attempts"]:
        result = legacy_attempt(isolated_builds, output, attempt["cut"])
        assert {
            "result": result,
            "stage": legacy_remainder(stage, original),
            "output": assembly_destination(output, winner),
        } == attempt["expected"]


class AssemblyCleanupCase(TypedDict):
    id: str
    owned_retained: bool
    replacement_retained: bool


@pytest.mark.skipif(os.name != "posix", reason="POSIX permits moving an open directory")
@pytest.mark.parametrize("case", cases("platform-assembly-cleanup"))
def test_assembly_cleanup_stays_in_the_opened_draft(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, case: AssemblyCleanupCase
) -> None:
    stage = directory_stage_path(tmp_path / "dist", release.ASSEMBLY_STAGE_PREFIX)
    stage.mkdir()
    draft, _ = create_marked_draft(
        stage, release.ASSEMBLY_STAGE_MARKER, stage.stat(), purpose="release assembly"
    )
    name = "hoimin-v1.2.3-windows-x86_64.zip"
    (draft / name).write_bytes(b"owned")
    original = tmp_path / "original"
    replacement = tmp_path / "replacement"
    replacement.mkdir()
    (replacement / name).write_bytes(b"independent")
    clear_files = release.clear_staged_files

    def clear_at_cut(
        directory: Path, filenames: tuple[str, ...], **options: int | None
    ) -> None:
        draft.rename(original)
        replacement.rename(draft)
        clear_files(directory, filenames, **options)

    monkeypatch.setattr(release, "clear_staged_files", clear_at_cut)
    with pytest.raises(ValueError, match="directory changed"):
        release.discard_assembly_stage(stage)

    assert (original / name).exists() == case["owned_retained"]
    assert (draft / name).exists() == case["replacement_retained"]
    assert (draft / name).read_bytes() == b"independent"
    assert (stage / release.ASSEMBLY_STAGE_MARKER).is_file()


class StageCleanupCase(TypedDict):
    id: str
    success: bool
    original_marker_retained: bool
    original_draft_retained: bool
    replacement_retained: bool


@pytest.mark.skipif(os.name != "posix", reason="POSIX permits moving an open directory")
@pytest.mark.parametrize("case", cases("platform-assembly-stage-cleanup"))
@pytest.mark.parametrize("consumer", ["assembly", "pypi"])
def test_stage_marker_cleanup_stays_in_the_opened_stage(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    case: StageCleanupCase,
    consumer: str,
) -> None:
    output = tmp_path / "dist"
    if consumer == "assembly":
        stage = directory_stage_path(output, release.ASSEMBLY_STAGE_PREFIX)
        marker = release.ASSEMBLY_STAGE_MARKER
        discard_stage = release.discard_assembly_stage
        discard_draft = release.discard_assembly_draft
        module, callback = release, "discard_assembly_draft"
    else:
        stage = pypi_staging.stage_path(output)
        marker = pypi_staging.MARKER
        discard_stage = pypi_staging.discard_stage
        discard_draft = pypi_staging.discard_draft
        module, callback = pypi_staging, "discard_draft"

    stage.mkdir()
    draft, _ = create_marked_draft(stage, marker, stage.stat(), purpose=consumer)
    (draft / "hoimin-v1.2.3-windows-x86_64.whl").write_bytes(b"owned")
    original = tmp_path / "original"
    replacement = tmp_path / "replacement"
    replacement.mkdir()
    (replacement / marker).touch()
    other_child = replacement / DRAFT / "hoimin-v1.2.3-windows-x86_64.whl"
    if case["id"] == "replaced_before_child_open":
        other_child.parent.mkdir()
        other_child.write_bytes(b"independent")

    def move_stage() -> None:
        stage.rename(original)
        replacement.rename(stage)

    def discard_at_cut(
        draft: Path, identity: os.stat_result, parent_fd: int | None
    ) -> None:
        if case["id"] == "replaced_before_child_open":
            move_stage()
        discard_draft(draft, identity, parent_fd)
        if case["id"] == "replaced_after_child_removed":
            move_stage()

    monkeypatch.setattr(module, callback, discard_at_cut)
    if case["success"]:
        discard_stage(stage)
        assert not stage.exists()
    else:
        with pytest.raises(ValueError, match="directory changed"):
            discard_stage(stage)
        assert stage.exists() == case["replacement_retained"]
        assert (stage / marker).read_bytes() == b""
        if case["id"] == "replaced_before_child_open":
            assert (stage / DRAFT / other_child.name).read_bytes() == b"independent"
    assert (original / marker).is_file() == case["original_marker_retained"]
    assert (original / DRAFT).is_dir() == case["original_draft_retained"]


class DirectoryRemovalCase(TypedDict):
    owned_removed: bool
    replacement_retained: bool


@pytest.mark.skipif(os.name != "posix", reason="POSIX permits moving an open directory")
@pytest.mark.parametrize("case", cases("stage-directory-removal"))
@pytest.mark.parametrize("consumer", ["assembly", "pypi"])
@pytest.mark.parametrize("entry", ["stage", "draft"])
def test_final_cleanup_removes_the_entry_in_the_checked_parent(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    consumer: str,
    entry: str,
    case: DirectoryRemovalCase,
) -> None:
    parent = tmp_path / "installed"
    parent.mkdir()
    output = parent / "dist"
    if consumer == "assembly":
        stage = directory_stage_path(output, release.ASSEMBLY_STAGE_PREFIX)
        marker = release.ASSEMBLY_STAGE_MARKER
        discard_stage = release.discard_assembly_stage
        discard_draft = release.discard_assembly_draft
    else:
        stage = pypi_staging.stage_path(output)
        marker = pypi_staging.MARKER
        discard_stage = pypi_staging.discard_stage
        discard_draft = pypi_staging.discard_draft
    stage.mkdir()
    draft, draft_identity = create_marked_draft(
        stage, marker, stage.stat(), purpose=consumer
    )
    target = stage if entry == "stage" else draft
    moved_parent = tmp_path / "moved"
    replacement_parent = tmp_path / "replacement"
    replacement = replacement_parent / target.name
    replacement.mkdir(parents=True)
    replacement_identity = replacement.lstat()
    rmdir = os.rmdir
    moved = False

    def remove_after_parent_swap(
        path: str | bytes | os.PathLike[str] | os.PathLike[bytes],
        *,
        dir_fd: int | None = None,
    ) -> None:
        nonlocal moved
        if os.fsdecode(path) in (str(target), target.name):
            target.parent.rename(moved_parent)
            replacement_parent.rename(target.parent)
            moved = True
        rmdir(path, dir_fd=dir_fd)

    monkeypatch.setattr(os, "rmdir", remove_after_parent_swap)
    if entry == "stage":
        discard_stage(stage)
    else:
        discard_draft(draft, draft_identity)

    assert moved
    assert target.is_dir() is case["replacement_retained"]
    if target.exists():
        assert os.path.samestat(target.lstat(), replacement_identity)
    assert (not (moved_parent / target.name).exists()) is case["owned_removed"]


class StageParentLeaseCase(TypedDict):
    id: str
    locked_target_selected: bool
    replacement_preserved: bool


class PublicationParentsCase(TypedDict):
    id: str
    replacement_retained: bool
    approved_in_leased_parent: bool
    accepted: bool


@pytest.mark.skipif(os.name != "posix", reason="POSIX permits moving an open parent")
@pytest.mark.parametrize("consumer", ["assembly", "pypi"])
@pytest.mark.parametrize("case", cases("stage-publication-parents"))
def test_publication_uses_the_checked_rename_parents(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    consumer: str,
    case: PublicationParentsCase,
) -> None:
    parent = tmp_path / "current"
    parent.mkdir()
    output = parent / "dist"
    name = "hoimin-v1.2.3-windows-x86_64.whl"
    approved = b"checked bytes"
    if consumer == "assembly":
        stage = directory_stage_path(output, release.ASSEMBLY_STAGE_PREFIX)
        staging = release.release_assembly_draft(output)
    else:
        stage = pypi_staging.stage_path(output)
        staging = pypi_release.new_staging_output(
            output, approved={name: hashlib.sha256(approved).hexdigest()}
        )

    saved = tmp_path / "moved"
    incoming = tmp_path / "incoming"
    move_parent = case["id"] == "output_parent"
    directory_to_move = parent if move_parent else stage
    incoming_draft = (incoming / stage.name if move_parent else incoming) / DRAFT
    incoming_draft.mkdir(parents=True)
    (incoming_draft / name).write_bytes(b"independent bytes")
    load_library = release_staging.ctypes.CDLL

    def move_before_rename(name: None, *, use_errno: bool) -> CDLL:
        if not saved.exists():
            directory_to_move.rename(saved)
            incoming.rename(directory_to_move)
        return load_library(name, use_errno=use_errno)

    failure: OSError | ValueError | None = None
    monkeypatch.setattr(release_staging.ctypes, "CDLL", move_before_rename)
    try:
        with staging as (draft, _):
            (draft / name).write_bytes(approved)
    except (OSError, ValueError) as error:
        failure = error

    replacement = stage / DRAFT / name
    assert replacement.is_file() is case["replacement_retained"]
    if replacement.is_file():
        assert replacement.read_bytes() == b"independent bytes"
    published = saved / output.name if move_parent else output
    assert ((published / name).read_bytes() == approved) is case[
        "approved_in_leased_parent"
    ]
    assert (failure is None) is case["accepted"]
    if failure is not None:
        assert "directory changed" in str(failure)
    if move_parent:
        assert not output.exists()


class PublicationCollisionCase(TypedDict):
    reports_collision: bool
    reclaims_opened_stage: bool
    preserves_replacement: bool


class PrivateDraftRollbackCase(TypedDict):
    rollback_occupied: bool
    retained_at_draft: bool
    retained_in_private_slot: bool
    published: bool


@pytest.mark.skipif(os.name != "posix", reason="POSIX permits moving an open draft")
@pytest.mark.parametrize("consumer", ["assembly", "pypi"])
@pytest.mark.parametrize("case", cases("private-draft-rollback"))
def test_replaced_draft_stays_private_during_publication(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    consumer: str,
    case: PrivateDraftRollbackCase,
) -> None:
    output = tmp_path / "dist"
    name = "hoimin-v1.2.3-windows-x86_64.whl"
    approved = b"approved bytes"
    if consumer == "assembly":
        stage = directory_stage_path(output, release.ASSEMBLY_STAGE_PREFIX)
        staging = release.release_assembly_draft(output)
    else:
        stage = pypi_staging.stage_path(output)
        staging = pypi_release.new_staging_output(
            output, approved={name: hashlib.sha256(approved).hexdigest()}
        )
    draft = stage / DRAFT
    saved = tmp_path / "original"
    load_library = release_staging.ctypes.CDLL
    calls = 0
    rollback_occupied = case["rollback_occupied"]

    def replace_at_rename(path: None, *, use_errno: bool) -> CDLL:
        nonlocal calls
        calls += 1
        if calls == 1:
            draft.rename(saved)
            draft.mkdir()
            (draft / name).write_bytes(b"substituted bytes")
        elif calls == 2 and rollback_occupied:
            draft.mkdir()
            (draft / name).write_bytes(b"new contender")
        return load_library(path, use_errno=use_errno)

    monkeypatch.setattr(release_staging.ctypes, "CDLL", replace_at_rename)
    expected_error = "unexpected contents" if rollback_occupied else "directory changed"
    with pytest.raises(ValueError, match=expected_error), staging as (target, _):
        (target / name).write_bytes(approved)

    assert output.exists() is case["published"]
    assert (saved / name).read_bytes() == approved
    assert ((draft / name).read_bytes() == b"substituted bytes") is case[
        "retained_at_draft"
    ]
    candidates = [
        entry for entry in stage.iterdir() if entry.is_dir() and entry != draft
    ]
    assert bool(candidates) is case["retained_in_private_slot"]
    if candidates:
        (candidate,) = candidates
        assert (draft / name).read_bytes() == b"new contender"
        assert (candidate / name).read_bytes() == b"substituted bytes"


class PrivateDraftRecoveryCase(TypedDict):
    id: str
    reclaimed: bool


@pytest.mark.parametrize("consumer", ["assembly", "pypi"])
@pytest.mark.parametrize("case", cases("private-draft-recovery"))
def test_recovery_after_move_to_private_name(
    tmp_path: Path, consumer: str, case: PrivateDraftRecoveryCase
) -> None:
    output = tmp_path / "dist"
    name = "hoimin-v1.2.3-windows-x86_64.whl"
    if consumer == "assembly":
        stage = directory_stage_path(output, release.ASSEMBLY_STAGE_PREFIX)
        marker = release.ASSEMBLY_STAGE_MARKER
        discard_stage = release.discard_assembly_stage
    else:
        stage = pypi_staging.stage_path(output)
        marker = pypi_staging.MARKER
        discard_stage = pypi_staging.discard_stage

    stage.mkdir()
    draft, _ = create_marked_draft(stage, marker, stage.stat(), purpose=consumer)
    candidate = stage / (".publish-" + "a" * 32)
    receipt = case["id"]
    if receipt == "foreign":
        draft.rename(tmp_path / "retained")
        candidate.mkdir()
    else:
        draft.rename(candidate)
    if receipt == "empty":
        (stage / marker).write_bytes(b"")
    (candidate / name).write_bytes(b"unfinished")

    if case["reclaimed"]:
        discard_stage(stage)
        assert not stage.exists()
    else:
        expected_error = (
            "missing .* draft receipt" if receipt == "empty" else "directory changed"
        )
        with pytest.raises(ValueError, match=expected_error):
            discard_stage(stage)
        assert (candidate / name).read_bytes() == b"unfinished"
        assert (stage / marker).is_file()
    assert not output.exists()


class CleanupRetryCase(TypedDict):
    schema: int
    cut: str
    reuse_draft: bool
    reuse_private: bool
    attempts: list[dict[str, str | bool]]


class CleanupInterruptedError(Exception):
    pass


def interrupt_cleanup(
    monkeypatch: pytest.MonkeyPatch,
    discard: Callable[[Path], None],
    stage: Path,
    marker: str,
    cut: str,
) -> None:
    clear = release_staging.clear_staged_files

    def interrupt(
        directory: Path, filenames: tuple[str, ...], *, directory_fd: int | None = None
    ) -> None:
        at_marker = directory == stage and filenames == (marker,)
        if at_marker and cut == "after_draft":
            raise CleanupInterruptedError
        clear(directory, filenames, directory_fd=directory_fd)
        if at_marker and cut == "after_marker":
            raise CleanupInterruptedError

    with monkeypatch.context() as patch:
        patch.setattr(release_staging, "clear_staged_files", interrupt)
        with pytest.raises(CleanupInterruptedError):
            discard(stage)


def cleanup_error(error: ValueError) -> str:
    message = str(error)
    if "unexpected contents" in message:
        return "unexpected_contents"
    if "draft directory changed" in message:
        return "changed_identity"
    if "staging marker" in message and "invalid" in message:
        return "invalid_marker"
    if "draft receipt" in message and "missing" in message:
        return "missing_receipt"
    raise error


type StageSnapshot = dict[Path, tuple[int, int, bytes | None]]


def stage_snapshot(stage: Path) -> StageSnapshot:
    # A refusal must leave every name, identity and payload intact.
    result = {}
    for path in (stage, *stage.rglob("*")):
        info = path.stat()
        result[path] = (
            info.st_dev,
            info.st_ino,
            path.read_bytes() if path.is_file() else None,
        )
    return result


def prepare_assembly_output(output: Path, *, occupied: bool) -> StageSnapshot | None:
    if not occupied:
        return None
    output.mkdir()
    (output / "winner").write_bytes(b"contender")
    return stage_snapshot(output)


def assembly_destination(output: Path, winner: StageSnapshot | None) -> str:
    if winner is not None:
        assert stage_snapshot(output) == winner
        return "contender"
    if not os.path.lexists(output):
        return "absent"
    checksums(output, "1.2.3", "a" * 40, verify=True)
    return "installed"


@pytest.mark.parametrize("consumer", ["assembly", "pypi"])
@pytest.mark.parametrize("case", cases(kind="cleanup-retry"))
def test_retry_after_interrupted_private_draft_cleanup(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    consumer: str,
    case: CleanupRetryCase,
) -> None:
    assert case["schema"] == 1
    assert len(case["attempts"]) == 2
    output = tmp_path / "dist"
    if consumer == "assembly":
        stage = directory_stage_path(output, release.ASSEMBLY_STAGE_PREFIX)
        marker = release.ASSEMBLY_STAGE_MARKER
        discard = release.discard_assembly_stage
    else:
        stage = pypi_staging.stage_path(output)
        marker = pypi_staging.MARKER
        discard = pypi_staging.discard_stage

    stage.mkdir()
    draft, identity = create_marked_draft(stage, marker, stage.stat(), purpose=consumer)
    candidate = stage / (release_staging.PUBLISH_PREFIX + "a" * 32)
    draft.rename(candidate)
    name = "hoimin-v1.2.3-windows-x86_64.whl"
    (candidate / name).write_bytes(b"approved")

    # Allocate both contenders while the approved inode still exists.
    replacements = []
    for target, reuse in (
        (draft, case["reuse_draft"]),
        (candidate, case["reuse_private"]),
    ):
        if reuse:
            source = tmp_path / target.name
            source.mkdir()
            assert not os.path.samestat(identity, source.stat())
            (source / name).write_bytes(target.name.encode())
            replacements.append((source, target))

    if case["cut"] != "before_draft":
        interrupt_cleanup(monkeypatch, discard, stage, marker, case["cut"])
        assert not candidate.exists()
        assert (stage / marker).exists() == (case["cut"] == "after_draft")
    for source, target in replacements:
        source.rename(target)

    original = stage_snapshot(stage)
    for expected in case["attempts"]:
        try:
            discard(stage)
        except ValueError as error:
            result = cleanup_error(error)
        else:
            result = "cleared"
        assert {
            "result": result,
            "stage": stage.is_dir(),
            "marker": (stage / marker).is_file(),
            "draft": draft.is_dir(),
            "private": candidate.is_dir(),
        } == expected
        if expected["stage"]:
            assert stage_snapshot(stage) == original
        assert not output.exists()


class DraftClaimCase(TypedDict):
    schema: int
    private: bool
    replaced: bool
    marker: str
    live: str
    restart: str


CLAIM_WHEEL = "hoimin-v1.2.3-windows-x86_64.whl"


def arrange_claim(case: DraftClaimCase, draft: Path, marker: Path, peer: Path) -> None:
    (draft / CLAIM_WHEEL).write_bytes(b"original")
    peer.mkdir()
    (peer / CLAIM_WHEEL).write_bytes(b"replacement")
    original = marker.read_bytes()
    replacement = release_staging.draft_receipt(peer.stat())
    assert original == release_staging.draft_receipt(draft.stat())
    assert original != replacement
    if case["replaced"]:
        draft.rename(peer.with_name("saved"))
        peer.rename(draft)
    if case["private"]:
        draft.rename(draft.with_name(release_staging.PUBLISH_PREFIX + "a" * 32))

    if case["marker"] == "missing":
        marker.unlink()
    else:
        marker.write_bytes(
            {
                "original": original,
                "replacement": replacement,
                "truncated": original.removesuffix(b"\n"),
                "empty": b"",
            }[case["marker"]]
        )


@pytest.mark.parametrize("consumer", ["assembly", "pypi"])
@pytest.mark.parametrize("case", cases(kind="draft-claim"))
def test_draft_claim_during_cleanup_and_restart(
    tmp_path: Path, case: DraftClaimCase, consumer: str
) -> None:
    assert case["schema"] == 1
    output = tmp_path / "dist"
    if consumer == "assembly":
        stage = directory_stage_path(output, release.ASSEMBLY_STAGE_PREFIX)
        marker = stage / release.ASSEMBLY_STAGE_MARKER
    else:
        stage = pypi_staging.stage_path(output)
        marker = stage / pypi_staging.MARKER

    before: StageSnapshot = {}

    def abort_attempt(*, live: bool) -> None:
        nonlocal before
        staging = (
            release.release_assembly_draft(output)
            if consumer == "assembly"
            else pypi_release.new_staging_output(output, approved={})
        )
        with staging as (draft, _):
            if live:
                arrange_claim(case, draft, marker, tmp_path / "peer")
                before = stage_snapshot(stage)
            # Exercise finally without publishing. On retry the abandoned
            # stage is inspected before the second context can yield.
            raise CleanupInterruptedError

    for live, expected in ((True, case["live"]), (False, case["restart"])):
        with pytest.raises((CleanupInterruptedError, ValueError)) as failure:
            abort_attempt(live=live)
        assert before
        error = failure.value
        if isinstance(error, CleanupInterruptedError):
            result = "cleared"
        else:
            assert isinstance(error.__context__, CleanupInterruptedError) == live
            result = cleanup_error(error)
        assert result == expected
        assert not output.exists()
        if expected == "cleared":
            assert not stage.exists()
        else:
            assert stage_snapshot(stage) == before
        if case["replaced"]:
            assert (tmp_path / "saved" / CLAIM_WHEEL).read_bytes() == b"original"


class PublicationCleanupCase(TypedDict):
    schema: int
    contender: bool
    faults: list[str]
    attempts: list[dict[str, str | bool]]


class InjectedCleanupError(OSError):
    pass


def fail_cleanup_operation(
    patch: pytest.MonkeyPatch, stage: Path, consumer: str, fault: str
) -> None:
    if fault == "none":
        return
    if fault == "draft":
        module, operation = (
            (release, "discard_assembly_draft")
            if consumer == "assembly"
            else (pypi_staging, "discard_draft")
        )
    else:
        module = release_staging
        operation = {
            "marker": "clear_staged_files",
            "directory": "remove_empty_directory",
        }[fault]
    original = getattr(module, operation)

    def fail_at_stage(path: Path, *args: object, **kwargs: object) -> None:
        # PyPI also calls the shared helpers on the draft itself.
        if path == stage or (fault == "draft" and path.parent == stage):
            raise InjectedCleanupError(fault)
        original(path, *args, **kwargs)

    patch.setattr(module, operation, fail_at_stage)


def publication_error(error: OSError) -> tuple[str, bool]:
    if isinstance(error, InjectedCleanupError):
        cause = error.__context__
        if cause is None:
            return "cleanup_failed", False
        if isinstance(cause, FileExistsError) and cause.errno == EEXIST:
            return "cleanup_failed", True
    if isinstance(error, FileExistsError) and error.errno == EEXIST:
        return "occupied", False
    raise error


def publication_remainder(stage: Path, marker: str, receipt: bytes) -> str:
    if not stage.exists():
        return "absent"
    entries = {p.name for p in stage.iterdir()}
    if not entries:
        return "empty"
    assert (stage / marker).read_bytes() == receipt
    entries.remove(marker)
    if not entries:
        return "marked"
    (private,) = entries
    assert private.startswith(release_staging.PUBLISH_PREFIX)
    assert release_staging.draft_receipt((stage / private).stat()) == receipt
    assert (stage / private / CLAIM_WHEEL).read_bytes() == b"approved"
    return "private"


@pytest.mark.parametrize("consumer", ["assembly", "pypi"])
@pytest.mark.parametrize("case", cases(kind="publication-cleanup"))
def test_publication_cleanup_failure_and_retry(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    consumer: str,
    case: PublicationCleanupCase,
) -> None:
    assert case["schema"] == 1
    assert len(case["attempts"]) == 3
    output = tmp_path / "dist"
    if consumer == "assembly":
        stage = directory_stage_path(output, release.ASSEMBLY_STAGE_PREFIX)
        marker = release.ASSEMBLY_STAGE_MARKER
    else:
        stage = pypi_staging.stage_path(output)
        marker = pypi_staging.MARKER

    receipt = b""
    winner: os.stat_result | None = None
    installed: StageSnapshot | None = None
    for index, (fault, expected) in enumerate(
        zip(case["faults"], case["attempts"], strict=True)
    ):
        staging = (
            release.release_assembly_draft(output)
            if consumer == "assembly"
            else pypi_release.new_staging_output(
                output, approved={CLAIM_WHEEL: hashlib.sha256(b"approved").hexdigest()}
            )
        )
        with monkeypatch.context() as patch:
            fail_cleanup_operation(patch, stage, consumer, fault)
            try:
                with staging as (draft, receipt):
                    assert index == 0, (
                        "retry admitted a draft despite an occupied output"
                    )
                    (draft / CLAIM_WHEEL).write_bytes(b"approved")
                    if case["contender"]:
                        output.mkdir()
                        (output / CLAIM_WHEEL).write_bytes(b"contender")
                    winner = (output if case["contender"] else draft).stat()
            except OSError as error:
                result, context = publication_error(error)
            else:
                result, context = "published", False

        assert winner is not None
        assert os.path.samestat(winner, output.stat())
        if installed is None:
            installed = stage_snapshot(output)
        assert stage_snapshot(output) == installed
        payload = (output / CLAIM_WHEEL).read_bytes()
        assert {
            "result": result,
            "collision_context": context,
            "output": {b"approved": "installed", b"contender": "contender"}[payload],
            "stage": publication_remainder(stage, marker, receipt),
        } == expected


@pytest.mark.parametrize("consumer", ["assembly", "pypi"])
def test_publish_retry_reclaims_an_interrupted_private_draft(
    tmp_path: Path, consumer: str
) -> None:
    output = tmp_path / "dist"
    name = "hoimin-v1.2.3-windows-x86_64.whl"
    if consumer == "assembly":
        stage = directory_stage_path(output, release.ASSEMBLY_STAGE_PREFIX)
        staging = release.release_assembly_draft(output)
    else:
        stage = pypi_staging.stage_path(output)
        staging = pypi_release.new_staging_output(
            output, approved={name: hashlib.sha256(b"retry").hexdigest()}
        )
    crashed = command(
        sys.executable,
        "-c",
        """\
import os
import sys
from pathlib import Path
from unittest.mock import patch

from tools import pypi_release, release, release_staging

output, name, consumer = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
move = release_staging._rename_new_directory

def move_and_exit(source, target, source_fd, target_fd):
    move(source, target, source_fd, target_fd)
    if target.name.startswith(release_staging.PUBLISH_PREFIX):
        os._exit(74)

staging = (
    release.release_assembly_draft(output) if consumer == "assembly"
    else pypi_release.new_staging_output(output, approved={})
)
with (
    patch.object(release_staging, "_rename_new_directory", move_and_exit),
    staging as (draft, _),
):
    (draft / name).write_bytes(b"interrupted")
""",
        str(output),
        name,
        consumer,
        cwd=ROOT,
    )
    assert crashed.returncode == 74, crashed.stderr
    (captured,) = [entry for entry in stage.iterdir() if entry.is_dir()]
    assert captured.name.startswith(release_staging.PUBLISH_PREFIX)
    assert (captured / name).read_bytes() == b"interrupted"
    assert not output.exists()

    with staging as (draft, _):
        (draft / name).write_bytes(b"retry")
    assert (output / name).read_bytes() == b"retry"
    assert not stage.exists()


@pytest.mark.skipif(os.name != "posix", reason="POSIX permits moving an open parent")
@pytest.mark.parametrize("consumer", ["assembly", "pypi"])
@pytest.mark.parametrize("case", cases("publication-collision-recovery"))
def test_publish_collision_reclaims_draft_in_moved_parent(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    consumer: str,
    case: PublicationCollisionCase,
) -> None:
    parent = tmp_path / "current"
    parent.mkdir()
    output = parent / "dist"
    name = "hoimin-v1.2.3-windows-x86_64.whl"
    approved = b"checked bytes"
    if consumer == "assembly":
        stage = directory_stage_path(output, release.ASSEMBLY_STAGE_PREFIX)
        staging = release.release_assembly_draft(output)
    else:
        stage = pypi_staging.stage_path(output)
        staging = pypi_release.new_staging_output(
            output, approved={name: hashlib.sha256(approved).hexdigest()}
        )
    saved = tmp_path / "moved"
    replacement_file = stage / DRAFT / name
    load_library = release_staging.ctypes.CDLL

    def occupy_then_move(name: None, *, use_errno: bool) -> CDLL:
        if not saved.exists():
            output.mkdir()
            (output / "contender").write_bytes(b"preexisting output")
            parent.rename(saved)
            replacement_file.parent.mkdir(parents=True)
            replacement_file.write_bytes(b"another attempt")
        return load_library(name, use_errno=use_errno)

    monkeypatch.setattr(release_staging.ctypes, "CDLL", occupy_then_move)
    with pytest.raises(FileExistsError) as failure, staging as (draft, _):
        (draft / name).write_bytes(approved)

    assert (failure.value.errno == EEXIST) is case["reports_collision"]
    assert (saved / output.name / "contender").read_bytes() == b"preexisting output"
    assert (not (saved / stage.name).exists()) is case["reclaims_opened_stage"]
    assert not output.exists()
    assert replacement_file.is_file() is case["preserves_replacement"]
    if replacement_file.is_file():
        assert replacement_file.read_bytes() == b"another attempt"


def attempt_stage_recovery(consumer: str, output: Path) -> None:
    if consumer == "pypi_reclaim":
        pypi_staging.reclaim_staging_output(output)
        return
    staging = (
        release.release_assembly_draft(output)
        if consumer == "assembly"
        else pypi_release.new_staging_output(output, approved={})
    )
    with staging:
        pytest.fail("the operation admitted a draft in the replacement parent")


@pytest.mark.skipif(os.name != "posix", reason="requires a movable locked directory")
@pytest.mark.parametrize("consumer", ["assembly", "pypi_prepare", "pypi_reclaim"])
@pytest.mark.parametrize("case", cases("stage-parent-recovery"))
def test_a_stale_parent_lock_cannot_reclaim_the_new_owners_stage(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    consumer: str,
    case: StageParentLeaseCase,
) -> None:
    parent = tmp_path / "original"
    parent.mkdir()
    moved = tmp_path / "moved"
    output = parent / "dist"
    if consumer == "assembly":
        stage = directory_stage_path(output, release.ASSEMBLY_STAGE_PREFIX)
        marker = release.ASSEMBLY_STAGE_MARKER
        module = release_staging
    else:
        stage = pypi_staging.stage_path(output)
        marker = pypi_staging.MARKER
        module = pypi_release if consumer == "pypi_prepare" else pypi_staging
    stage.mkdir()
    (stage / marker).touch()
    asset = "hoimin-v1.2.3-windows-x86_64.whl"
    identify = release_staging.regular_directory_identity

    with ExitStack() as contender:

        def move_parent() -> None:
            parent.rename(moved)
            parent.mkdir()
            contender.enter_context(directory_lock(parent, blocking=False))
            stage.mkdir()
            draft, _ = create_marked_draft(
                stage, marker, stage.stat(), purpose=consumer
            )
            (draft / asset).write_bytes(b"active")

        @contextmanager
        def lock_then_move(
            path: Path, *, blocking: bool = True, parent_fd: int | None = None
        ) -> Generator[DirectoryLease]:
            with directory_lock(
                path, blocking=blocking, parent_fd=parent_fd
            ) as original_lock:
                if path == parent and case["id"] == "parent_replaced_after_lock":
                    move_parent()
                yield original_lock

        def inspect_stage(
            path: Path, *, purpose: str, directory_fd: int | None = None
        ) -> os.stat_result:
            if (
                path == stage
                and case["id"] == "parent_replaced_before_stage_inspection"
                and not moved.exists()
            ):
                move_parent()
            return identify(path, purpose=purpose, directory_fd=directory_fd)

        monkeypatch.setattr(module, "directory_lock", lock_then_move)
        monkeypatch.setattr(
            release_staging, "regular_directory_identity", inspect_stage
        )
        with pytest.raises(OSError, match="directory changed"):
            attempt_stage_recovery(consumer, output)

    assert moved.is_dir()
    assert (not (moved / stage.name).exists()) is case["locked_target_selected"]
    active = stage / DRAFT / asset
    assert active.is_file() is case["replacement_preserved"]
    if active.exists():
        assert active.read_bytes() == b"active"
        assert (stage / marker).is_file()
    assert not output.exists()


@pytest.mark.skipif(os.name != "posix", reason="requires a movable locked directory")
@pytest.mark.parametrize("consumer", ["assembly", "pypi"])
@pytest.mark.parametrize("case", cases("stage-parent-creation"))
def test_stage_creation_uses_the_locked_parent_after_its_path_is_replaced(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    consumer: str,
    case: StageParentLeaseCase,
) -> None:
    parent = tmp_path / "original"
    parent.mkdir()
    moved = tmp_path / "moved"
    output = parent / "dist"
    if consumer == "assembly":
        stage = directory_stage_path(output, release.ASSEMBLY_STAGE_PREFIX)
        staging = release.release_assembly_draft(output)
    else:
        stage = pypi_staging.stage_path(output)
        staging = pypi_release.new_staging_output(output, approved={})
    mkdir = os.mkdir
    created_in_lease = None

    def mkdir_after_move(
        path: str | bytes | os.PathLike[str] | os.PathLike[bytes],
        mode: int = 0o777,
        *,
        dir_fd: int | None = None,
    ) -> None:
        nonlocal created_in_lease
        claim = os.fsdecode(path) in (str(stage), stage.name)
        if claim:
            parent.rename(moved)
            parent.mkdir()
        mkdir(path, mode, dir_fd=dir_fd)
        if claim:
            created_in_lease = (moved / stage.name).is_dir()
            assert (not stage.exists()) is case["replacement_preserved"]

    monkeypatch.setattr(os, "mkdir", mkdir_after_move)
    with pytest.raises(OSError, match="directory changed"), staging:
        pytest.fail("the operation admitted a stage in the replacement parent")

    assert created_in_lease is case["locked_target_selected"]
    assert not (moved / stage.name).exists()
    assert not output.exists()


class StageCreationCase(TypedDict):
    id: str
    original_marked: bool
    replacement_marked: bool


@pytest.mark.skipif(os.name != "posix", reason="POSIX permits moving an open directory")
@pytest.mark.parametrize("case", cases("platform-assembly-stage-creation"))
@pytest.mark.parametrize("consumer", ["assembly", "pypi"])
def test_stage_creation_stays_in_the_claimed_parent(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    case: StageCreationCase,
    consumer: str,
) -> None:
    output = tmp_path / "dist"
    if consumer == "assembly":
        stage = directory_stage_path(output, release.ASSEMBLY_STAGE_PREFIX)
        marker = release.ASSEMBLY_STAGE_MARKER
        staging = release.release_assembly_draft(output)
    else:
        stage = pypi_staging.stage_path(output)
        marker = pypi_staging.MARKER
        staging = pypi_release.new_staging_output(output, approved={})

    original = tmp_path / "original"
    open_path = Path.open
    open_fd = os.open
    mkdir = os.mkdir

    def replace_stage() -> None:
        if not original.exists():
            stage.rename(original)
            stage.mkdir()

    def marker_by_name(path: Path, mode: str = "r") -> IO[Any]:
        if path == stage / marker and mode == "xb":
            replace_stage()
        return open_path(path, mode)

    def stage_or_marker_open(
        path: str | bytes | os.PathLike[str] | os.PathLike[bytes],
        flags: int,
        mode: int = 0o777,
        *,
        dir_fd: int | None = None,
    ) -> int:
        before_parent = case["id"] == "replaced_before_open" and (
            path == stage or (path == stage.name and dir_fd is not None)
        )
        before_marker = (
            case["id"] == "replaced_before_marker"
            and dir_fd is not None
            and path == marker
            and bool(flags & os.O_CREAT)
        )
        if before_parent or before_marker:
            replace_stage()
        return open_fd(path, flags, mode, dir_fd=dir_fd)

    def draft_mkdir(
        path: str | bytes | os.PathLike[str] | os.PathLike[bytes],
        mode: int = 0o777,
        *,
        dir_fd: int | None = None,
    ) -> None:
        if (
            case["id"] == "replaced_before_draft"
            and path == DRAFT
            and dir_fd is not None
        ):
            replace_stage()
        mkdir(path, mode, dir_fd=dir_fd)

    monkeypatch.setattr(Path, "open", marker_by_name)
    monkeypatch.setattr(os, "open", stage_or_marker_open)
    monkeypatch.setattr(os, "mkdir", draft_mkdir)
    with pytest.raises(ValueError, match="directory changed"), staging:
        pytest.fail("the replacement stage was admitted")

    assert not output.exists()
    assert stage.is_dir()
    assert (stage / marker).is_file() == case["replacement_marked"]
    assert (original / marker).is_file() == case["original_marked"]
    assert (original / DRAFT).is_dir() == case["original_marked"]


class AssemblyLeaseAttempt(TypedDict):
    parent_busy: bool
    draft_busy: bool
    expected: dict[str, str]


class AssemblyLeaseCase(TypedDict):
    schema: int
    stage: str
    occupied: bool
    attempts: list[AssemblyLeaseAttempt]


def assembly_lease_result(
    source: Path, output: Path, stage: Path, attempt: AssemblyLeaseAttempt
) -> str:
    if not (attempt["parent_busy"] or attempt["draft_busy"]):
        try:
            release.assemble_platform_artifacts(source, output, "1.2.3", "a" * 40)
        except FileExistsError as error:
            if error.errno != EEXIST or error.filename != str(output):
                raise
            return "occupied"
        except ValueError as error:
            if "unexpected contents in release assembly staging" not in str(error):
                raise
            return "foreign"
        return "assembled"

    # The caller must be a separate process even on systems with recursive locks.
    with ExitStack() as locks:
        if attempt["parent_busy"]:
            locks.enter_context(
                artifact_directory_lock(output.parent, purpose="fixture parent")
            )
        if attempt["draft_busy"]:
            locks.enter_context(
                artifact_directory_lock(stage / DRAFT, purpose="fixture draft")
            )
        child = command(
            sys.executable,
            str(ROOT / "tools/release.py"),
            "assemble",
            "--platform-artifacts",
            str(source),
            "--directory",
            str(output),
            "--version",
            "1.2.3",
            "--commit",
            "a" * 40,
            cwd=output.parent,
        )
    assert child.returncode == 1, child.stderr
    failure = child.stderr.strip().splitlines()[-1]
    if failure.startswith(
        "BlockingIOError: release assembly draft operation already running"
    ):
        return "draft_busy"
    assert failure.startswith(
        "BlockingIOError: release assembly operation already running"
    ), child.stderr
    return "parent_busy"


@pytest.mark.parametrize("case", cases("strict", kind="assembly-lease"))
def test_assembly_lease_retry_matches_lean(
    isolated_builds: Path, tmp_path: Path, case: AssemblyLeaseCase
) -> None:
    assert case["schema"] == 1
    output = tmp_path / "dist"
    stage = directory_stage_path(output, release.ASSEMBLY_STAGE_PREFIX)
    stage.mkdir()
    if case["stage"] == "foreign":
        (stage / "notes.txt").write_bytes(b"unrelated directory contents")
    else:
        draft = stage / DRAFT
        draft.mkdir()
        marker = stage / release.ASSEMBLY_STAGE_MARKER
        if case["stage"] == "partial":
            marker.touch()
            (draft / "hoimin-v1.2.3-windows-x86_64.zip").write_bytes(b"partial")
        else:
            assert case["stage"] == "checksum_draft"
            marker.write_bytes(release_staging.draft_receipt(draft.stat()))
            (draft / release.CHECKSUM_NAME).write_bytes(b"partial")
    before = stage_snapshot(stage)
    winner = prepare_assembly_output(output, occupied=case["occupied"])

    for attempt in case["attempts"]:
        result = assembly_lease_result(isolated_builds, output, stage, attempt)
        retained = os.path.lexists(stage)
        if retained:
            assert stage_snapshot(stage) == before
        assert {
            "result": result,
            "stage": case["stage"] if retained else "absent",
            "output": assembly_destination(output, winner),
        } == attempt["expected"]


def test_release_assembly_preserves_late_empty_destination(
    isolated_builds: Path, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    output = tmp_path / "dist"
    copy = shutil.copyfileobj
    contender: list[os.stat_result] = []

    def copy_with_contender(source: BinaryIO, destination: BinaryIO) -> None:
        copy(source, destination)
        if not contender:
            output.mkdir()
            contender.append(output.stat())

    monkeypatch.setattr(release.shutil, "copyfileobj", copy_with_contender)
    with pytest.raises(FileExistsError):
        release.assemble_platform_artifacts(isolated_builds, output, "1.2.3", "a" * 40)

    (original,) = contender
    assert os.path.samestat(original, output.stat())
    assert not list(output.iterdir())
    assert not list(tmp_path.glob(".release-assembly-*"))
