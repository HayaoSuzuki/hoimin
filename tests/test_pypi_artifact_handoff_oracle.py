from __future__ import annotations

import hashlib
import json
import os
import subprocess
import zipfile
from contextlib import chdir
from email.message import Message
from pathlib import Path
from typing import Any, TypedDict
from unittest.mock import patch
from urllib.error import HTTPError

import pytest
import yaml
from sigstore.errors import VerificationError
from sigstore.models import Bundle
from test_pypi_index_verification_oracle import (
    CONTENTS,
    NAMES,
    TAG,
    IndexName,
    IndexReplay,
)
from test_pypi_propagation_oracle import NORMAL
from test_pypi_provenance import build_attestation_bytes
from test_pypi_publication_oracle import invoke_release_cli, upload_eligible
from test_release import command

from tools import pypi_provenance

ROOT = Path(__file__).resolve().parents[1]
ACTION_SHA = "9000827ccba6bdab643e8b6fd33ac0654aef8333"
SDK_VERSION = "6.3.1"
UPSTREAM_SOURCES = {
    "download-artifact.ts": (
        "665dccdfa36cc93c7d75515fd93a9f97b8dee937b9b5517a15ba77d2a48f6934"
    ),
    "constants.ts": "be897649fd58f194827d17d933b2a08c529f53bb1c4a6284b38b10073ba0e4c9",
}
STAGED_FILES = {
    entry: path
    for index, wheel in enumerate(NAMES)
    for entry, path in [
        (f"wheel:{index}", wheel),
        (f"attestation:{index}", wheel + ".slsa.attestation"),
    ]
}
UNEXPECTED_WHEEL = f"hoimin-{TAG[1:]}-py3-none-win_arm64.whl"
FILES = STAGED_FILES | {
    "wheel:3": UNEXPECTED_WHEEL,
    "attestation:3": UNEXPECTED_WHEEL + ".slsa.attestation",
    "unexpected": f"hoimin-{TAG[1:]}.tar.gz",
}


class Expected(TypedDict):
    download: str
    entries: list[str]
    reports_output: bool
    requested: bool
    inspection: str
    upload_eligible: bool


class Fixture(TypedDict):
    schema: int
    mode: str
    id: str
    digest: str
    layout: str
    proof: str
    visible: bool
    expected: Expected


def cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/pypi-artifact-handoff.jsonl"
    rows = map(json.loads, corpus.read_text(encoding="utf-8").splitlines())
    return [
        pytest.param(row, id=row["id"])
        for row in rows
        if row["mode"] == "internal-fixture"
    ]


def build_proof(entry: str, proof: str) -> bytes:
    name = FILES[entry].removesuffix(".slsa.attestation")
    contents = CONTENTS["original"]
    predicate = pypi_provenance.SLSA
    if entry == "attestation:2":
        if proof == "malformed":
            return b"{"
        if proof == "wrong_wheel":
            name = NAMES[0]
        if proof == "wrong_digest":
            contents = CONTENTS["updated"]
        if proof == "wrong_predicate":
            predicate = pypi_provenance.PUBLISH
    return build_attestation_bytes(name, contents, predicate=predicate)


def write_archive(path: Path, layout: str, proof: str) -> dict[str, bytes]:
    omitted, extra = {
        "complete": ((), ()),
        "missing_wheel": (("wheel:2",), ()),
        "missing_attestation": (("attestation:2",), ()),
        "wrong_platform": (("wheel:2", "attestation:2"), ("wheel:3", "attestation:3")),
        "extra_distribution": ((), ("unexpected",)),
    }[layout]
    payload = {
        FILES[entry]: (
            build_proof(entry, proof)
            if entry.startswith("attestation:")
            else CONTENTS["original"]
        )
        for entry in (*STAGED_FILES, *extra)
        if entry not in omitted
    }
    with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        for name, content in payload.items():
            archive.writestr(name, content)
    return payload


def release_jobs() -> dict[str, Any]:
    path = ROOT / ".github/workflows/release.yml"
    return yaml.safe_load(path.read_text(encoding="utf-8"))["jobs"]


def test_release_pypi_jobs_require_the_producer_id_and_digest() -> None:
    jobs = release_jobs()
    prepare = jobs["pypi-prepare"]
    assert (
        prepare["outputs"]["artifact-id"] == "${{ steps.upload.outputs.artifact-id }}"
    )
    assert (
        prepare["outputs"]["artifact-digest"]
        == "${{ steps.upload.outputs.artifact-digest }}"
    )
    upload = next(step for step in prepare["steps"] if step.get("id") == "upload")
    assert upload["uses"].startswith("actions/upload-artifact@")
    assert upload["with"]["name"] == "${{ steps.prepare.outputs.artifact }}"
    scripts = set()
    for index in ("testpypi", "pypi"):
        for job in (index + "-inspect", index + "-publish", index):
            download = next(
                step
                for step in jobs[job]["steps"]
                if step.get("uses", "").startswith("actions/download-artifact@")
            )
            assert download["uses"] == f"actions/download-artifact@{ACTION_SHA}"
            assert download["with"] == {
                "artifact-ids": (
                    "${{ needs.pypi-prepare.outputs.artifact-id "
                    "|| 'missing-artifact-id' }}"
                ),
                "path": "release-archive",
                "skip-decompress": True,
            }
            steps = jobs[job]["steps"]
            verify = steps[steps.index(download) + 1]
            assert verify["name"] == "Verify and unpack prepared artifact"
            assert verify["env"] == {
                "ARTIFACT_DIGEST": "${{ needs.pypi-prepare.outputs.artifact-digest }}"
            }
            assert verify.get("if") == download.get("if")
            assert not verify.get("continue-on-error", False)
            scripts.add(verify["run"])
            assert not download.get("continue-on-error", False)
            assert not jobs[job].get("continue-on-error", False)
    assert len(scripts) == 1


def inspect_download(
    directory: Path,
    tmp_path: Path,
    *,
    visible: bool,
    index: IndexName,
    proof: str = "valid",
) -> tuple[str, bool]:
    assert directory.name == "dist"
    jobs = yaml.safe_load(
        (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
    )["jobs"]
    inspect = index + "-inspect"
    publisher = jobs[index + "-publish"]
    assert publisher["needs"] == ["pypi-prepare", inspect]
    assert jobs[inspect]["outputs"] == {
        "published": "${{ steps.inspect.outputs.published }}"
    }
    step = jobs[inspect]["steps"][-1]
    assert step["id"] == "inspect"
    assert "if" not in step
    reference = tmp_path / "reference-index-files"
    reference.mkdir()
    replay = IndexReplay(reference, [NORMAL] * len(NAMES), index=index)
    replay.directory = directory

    def authenticate_build(wheel: Path, bundle: Path, commit: str) -> None:
        replay.verify_build(wheel, bundle, commit)
        if not visible and proof == "wrong_commit" and wheel.name == NAMES[-1]:
            raise subprocess.CalledProcessError(1, "gh attestation verify")

    verify_dsse = replay.verify_dsse

    def authenticate_signature(bundle: Bundle, policy: object) -> tuple[str, bytes]:
        verified = verify_dsse(bundle, policy)
        if (
            not visible
            and proof == "bad_signature"
            and replay.events[-1] == ["verify_statement", len(NAMES) - 1]
        ):
            msg = "scripted signature rejection"
            raise VerificationError(msg)
        return verified

    def fetch(url: str) -> dict[str, object]:
        if url == f"{replay.base}/pypi/hoimin/{TAG[1:]}/json" and not visible:
            raise HTTPError(url, 404, "Not Found", Message(), None)
        return replay.fetch_json(url)

    output = tmp_path / "inspection-outputs"
    with (
        replay.instrument(fetch=fetch),
        patch.object(replay, "verify_dsse", side_effect=authenticate_signature),
        patch.object(pypi_provenance, "verify_build", side_effect=authenticate_build),
        chdir(directory.parent),
        patch.dict(os.environ, GITHUB_OUTPUT=str(output)),
    ):
        try:
            invoke_release_cli(step, index, "inspect")
        except ValueError as error:
            rejected = {
                "Expected 3 staged wheels": "staged_wheel_count",
                "Invalid wheel and attestation inventory": "invalid_upload_layout",
            }.get(str(error))
            if str(error).startswith("Invalid staged build attestation for "):
                rejected = "invalid_build_attestation"
            if rejected is None:
                raise
            assert not output.exists()
            return rejected, False
    published = output.read_text(encoding="utf-8")
    inspection = {"published=true\n": "verified", "published=false\n": "absent"}
    eligible = upload_eligible(inspect, publisher["steps"], published)
    return inspection[published], eligible


@pytest.mark.parametrize("entry_type", ["directory", "symlink"])
def test_upload_requires_regular_files(tmp_path: Path, entry_type: str) -> None:
    destination = tmp_path / "dist"
    destination.mkdir()
    for file in STAGED_FILES.values():
        (destination / file).touch()
    entry = destination / (NAMES[0] + ".slsa.attestation")
    entry.unlink()
    if entry_type == "directory":
        entry.mkdir()
    else:
        original = tmp_path / "build.attestation"
        original.touch()
        entry.symlink_to(original)
    assert inspect_download(destination, tmp_path, visible=False, index="testpypi") == (
        "invalid_upload_layout",
        False,
    )


def test_unparseable_build_attestation_blocks_upload(tmp_path: Path) -> None:
    destination = tmp_path / "dist"
    destination.mkdir()
    for file in STAGED_FILES.values():
        (destination / file).write_bytes(b"{}")

    assert inspect_download(destination, tmp_path, visible=False, index="testpypi") == (
        "invalid_build_attestation",
        False,
    )


def assert_handoff(
    fixture: Fixture,
    tmp_path: Path,
    payload: dict[str, bytes],
    transfer: dict[str, str | bool],
    *,
    index: IndexName,
) -> None:
    destination = tmp_path / "dist"
    retained = (
        {file.name: file.read_bytes() for file in destination.iterdir()}
        if destination.exists()
        else {}
    )
    assert retained == {
        FILES[entry]: payload[FILES[entry]] for entry in fixture["expected"]["entries"]
    }
    entries = [entry for entry, filename in FILES.items() if filename in retained]
    inspection, eligible = (
        inspect_download(
            destination,
            tmp_path,
            visible=fixture["visible"],
            index=index,
            proof=fixture["proof"],
        )
        if transfer["download"] == "downloaded"
        else ("blocked", False)
    )
    assert (
        transfer
        | {
            "entries": entries,
            "inspection": inspection,
            "upload_eligible": eligible,
        }
        == fixture["expected"]
    )


@pytest.mark.parametrize("fixture", cases())
@pytest.mark.parametrize("index", ["testpypi", "pypi"])
def test_pypi_inspection_after_archive_delivery_matches_lean(
    fixture: Fixture, tmp_path: Path, index: IndexName
) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    archive = tmp_path / "release.zip"
    destination = tmp_path / "dist"
    payload = write_archive(archive, fixture["layout"], fixture["proof"])
    status = "not_found"
    requested = fixture["digest"] != "not_found"
    if requested:
        expected_digest = {
            "matches": hashlib.sha256(archive.read_bytes()).hexdigest(),
            "mismatches": "0" * 64,
            "missing": None,
        }[fixture["digest"]]
        with zipfile.ZipFile(archive) as unpack:
            unpack.extractall(destination)
        actual_digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        status = (
            "downloaded" if expected_digest in {None, actual_digest} else "digest_error"
        )
    transfer = {
        "download": status,
        "reports_output": status == "downloaded",
        "requested": requested,
    }
    assert_handoff(fixture, tmp_path, payload, transfer, index=index)


def pinned_download_source() -> Path:
    configured = os.environ.get("HOIMIN_ARTIFACT_REPLAY_ROOT", "")
    if not configured:
        pytest.skip("fixed artifact action and SDK required for the upstream replay")
    upstream = Path(configured).resolve()
    for filename, digest in UPSTREAM_SOURCES.items():
        assert hashlib.sha256((upstream / filename).read_bytes()).hexdigest() == digest
    manifest = upstream / "node_modules/@actions/artifact/package.json"
    assert json.loads(manifest.read_text(encoding="utf-8"))["version"] == SDK_VERSION
    return upstream


@pytest.mark.parametrize("fixture", cases())
def test_pinned_artifact_download_and_inspection_match_lean(
    fixture: Fixture, tmp_path: Path
) -> None:
    upstream = pinned_download_source()
    archive = tmp_path / "release.zip"
    destination = tmp_path / "dist"
    payload = write_archive(archive, fixture["layout"], fixture["proof"])
    result = command(
        "node",
        str(ROOT / "tests/fixtures/pypi-artifact-download-replay.mts"),
        str(upstream),
        str(archive),
        str(destination),
        fixture["digest"],
        cwd=tmp_path,
    )
    assert result.returncode == 0, result.stderr
    observed = json.loads(result.stdout)
    status = "downloaded"
    if failure := observed.get("failure"):
        if "Digest validation failed for artifact(s): local-wheels" in failure:
            status = "digest_error"
        elif "Artifact 'local-wheels' not found" in failure:
            status = "not_found"
        else:
            pytest.fail(failure)
    assert observed["outputs"] == (
        {"download-path": str(destination)} if status == "downloaded" else {}
    )
    assert observed["files"] == sorted(
        FILES[entry] for entry in fixture["expected"]["entries"]
    )
    assert observed["requested"] == int(fixture["expected"]["requested"])
    transfer = {
        "download": status,
        "reports_output": bool(observed["outputs"]),
        "requested": bool(observed["requested"]),
    }
    assert_handoff(fixture, tmp_path, payload, transfer, index="testpypi")


class ProducerDigestFixture(TypedDict):
    id: str
    receipt: str | None
    downloaded: list[str]
    expected: str | None


def producer_digest_cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/pypi-artifact-handoff.jsonl"
    rows = map(json.loads, corpus.read_text(encoding="utf-8").splitlines())
    return [
        pytest.param(row, id=row["id"])
        for row in rows
        if row["mode"] == "producer-digest"
    ]


def verify_archive(tmp_path: Path, digest: str) -> subprocess.CompletedProcess[str]:
    verify_step = release_jobs()["pypi-publish"]["steps"][1]
    with patch.dict(os.environ, {"ARTIFACT_DIGEST": digest}):
        return command("bash", "-e", "-c", verify_step["run"], cwd=tmp_path)


@pytest.fixture
def producer_archives(tmp_path: Path) -> dict[str, bytes]:
    archives = {}
    for variant in ("prepared", "different"):
        archive = tmp_path / f"{variant}.zip"
        with zipfile.ZipFile(archive, "w") as bundle:
            bundle.writestr(NAMES[0], variant.encode())
        archives[variant] = archive.read_bytes()
    return archives | {"invalid_zip": b"incomplete artifact download"}


@pytest.mark.parametrize("case", producer_digest_cases())
def test_workflow_archive_verifier_matches_lean(
    case: ProducerDigestFixture, tmp_path: Path, producer_archives: dict[str, bytes]
) -> None:
    directory = tmp_path / "release-archive"
    directory.mkdir()
    for index, variant in enumerate(case["downloaded"]):
        output = directory / f"archive-{index}"
        if variant == "symlink":
            output.symlink_to(tmp_path / "prepared.zip")
        else:
            output.write_bytes(producer_archives[variant])
    receipt = (
        hashlib.sha256(producer_archives[case["receipt"]]).hexdigest()
        if case["receipt"] is not None
        else ""
    )
    result = verify_archive(tmp_path, receipt)
    destination = tmp_path / "dist"
    if case["expected"] is None:
        assert result.returncode != 0
        assert not destination.exists()
    else:
        assert result.returncode == 0, result.stderr
        assert {item.name: item.read_bytes() for item in destination.iterdir()} == {
            NAMES[0]: case["expected"].encode()
        }


@pytest.mark.parametrize("catalogue_digest", ["matches", "missing"])
@pytest.mark.parametrize("variant", ["prepared", "different"])
def test_pinned_raw_download_is_checked_against_producer(
    catalogue_digest: str,
    variant: str,
    tmp_path: Path,
    producer_archives: dict[str, bytes],
) -> None:
    upstream = pinned_download_source()
    directory = tmp_path / "release-archive"
    result = command(
        "node",
        str(ROOT / "tests/fixtures/pypi-artifact-download-replay.mts"),
        str(upstream),
        str(tmp_path / f"{variant}.zip"),
        str(directory),
        catalogue_digest,
        "raw",
        cwd=tmp_path,
    )
    assert result.returncode == 0, result.stderr
    observed = json.loads(result.stdout)
    assert "failure" not in observed, observed
    assert observed["requested"] == 1
    assert [item.read_bytes() for item in directory.iterdir()] == [
        producer_archives[variant]
    ]
    assert not (tmp_path / "dist").exists()
    result = verify_archive(
        tmp_path, hashlib.sha256(producer_archives["prepared"]).hexdigest()
    )
    if variant == "prepared":
        assert result.returncode == 0, result.stderr
        assert (tmp_path / "dist" / NAMES[0]).read_bytes() == b"prepared"
    else:
        assert result.returncode != 0
        assert (
            "Release artifact digest differs from the upload receipt" in result.stderr
        )
        assert not (tmp_path / "dist").exists()
