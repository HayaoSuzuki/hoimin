from __future__ import annotations

import hashlib
import json
import os
import zipfile
from pathlib import Path
from typing import NotRequired, TypedDict

import pytest
import yaml
from test_pypi_artifact_handoff_oracle import (
    FILES,
    NAMES,
    SDK_VERSION,
    inspect_download,
)
from test_pypi_index_verification_oracle import CONTENTS
from test_pypi_provenance import build_attestation_bytes
from test_release import command

ROOT = Path(__file__).resolve().parents[1]
ACTION_SHA = "cf430e030ddbb5b0abf93d22962f4752f3646cd9"
UPSTREAM_SOURCES = {
    "src/upload/constants.ts": (
        "df9f4735c7d401fba698eef69e42d29c0f95881a5037d38e7e519e88d408564b"
    ),
    "src/upload/input-helper.ts": (
        "982def8793858e4976192f3f5ade26f1e843eee069922a974228648dafc1298c"
    ),
    "src/upload/upload-artifact.ts": (
        "645c95f89c7fa74b171875f9a8855314c6daf8ec08c46f796fd16fc197a22c2e"
    ),
    "src/shared/search.ts": (
        "4cbd489c239640073ee1bd17b9f941aabcf34cb7f41d68edd2264ee0438174e9"
    ),
    "src/shared/upload-artifact.ts": (
        "bfab1f3c0e5ada3dd46e64addb583730dd84e17a47f06e24f9bda3cd50b9153b"
    ),
}


class Change(TypedDict):
    when: str
    file: NotRequired[str]


class Expected(TypedDict):
    status: str
    archive: list[str] | None
    calls: list[str]
    warned: bool
    inspection: str
    upload_eligible: bool


class Fixture(TypedDict):
    schema: int
    mode: str
    id: str
    selected: list[str]
    change: Change
    visible: bool
    expected: Expected


def cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/pypi-artifact-producer.jsonl"
    rows = map(json.loads, corpus.read_text(encoding="utf-8").splitlines())
    return [pytest.param(row, id=row["id"]) for row in rows]


def content(entry: str) -> bytes:
    if entry.startswith("attestation:"):
        return build_attestation_bytes(
            NAMES[int(entry.removeprefix("attestation:"))], CONTENTS["original"]
        )
    return CONTENTS["original"] if entry.startswith("wheel:") else b"{}"


def test_pypi_preparation_upload_uses_the_pinned_glob() -> None:
    path = ROOT / ".github/workflows/release.yml"
    job = yaml.safe_load(path.read_text(encoding="utf-8"))["jobs"]["pypi-prepare"]
    upload = job["steps"][-1]
    assert upload["uses"] == f"actions/upload-artifact@{ACTION_SHA}"
    assert upload["with"] == {
        "name": "${{ steps.prepare.outputs.artifact }}",
        "path": "dist/*",
        "if-no-files-found": "error",
        "retention-days": 7,
    }
    assert not upload.get("continue-on-error", False)


def inspect_archive(
    archive: Path, tmp_path: Path, *, visible: bool
) -> tuple[str, bool]:
    destination = tmp_path / "consumer" / "dist"
    with zipfile.ZipFile(archive) as packaged:
        packaged.extractall(destination)
    destination.mkdir(parents=True, exist_ok=True)
    return inspect_download(destination, tmp_path, visible=visible, index="testpypi")


@pytest.mark.parametrize("fixture", cases())
def test_inspection_of_producer_archive_matches_lean(
    fixture: Fixture, tmp_path: Path
) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    expected = fixture["expected"]
    selected = expected["archive"]
    observed = ("blocked", False)
    if selected is not None:
        archive = tmp_path / "artifact.zip"
        with zipfile.ZipFile(archive, "w") as packaged:
            for entry in selected:
                packaged.writestr(FILES[entry], content(entry))
        observed = inspect_archive(archive, tmp_path, visible=fixture["visible"])
    assert observed == (expected["inspection"], expected["upload_eligible"])


@pytest.mark.parametrize("fixture", cases())
def test_pinned_artifact_upload_and_inspection_match_lean(
    fixture: Fixture, tmp_path: Path
) -> None:
    configured = os.environ.get("HOIMIN_ARTIFACT_PRODUCER_REPLAY_ROOT", "")
    if not configured:
        pytest.skip(
            "fixed upload artifact action and SDK required for the upstream replay"
        )
    upstream = Path(configured).resolve()
    for filename, digest in UPSTREAM_SOURCES.items():
        assert hashlib.sha256((upstream / filename).read_bytes()).hexdigest() == digest
    manifest = upstream / "node_modules/@actions/artifact/package.json"
    assert json.loads(manifest.read_text(encoding="utf-8"))["version"] == SDK_VERSION
    stage = tmp_path / "dist"
    stage.mkdir()
    for entry in fixture["selected"]:
        (stage / FILES[entry]).write_bytes(content(entry))
    change = fixture["change"]
    archive = tmp_path / "artifact.zip"
    result = command(
        "node",
        str(ROOT / "tests/fixtures/pypi-artifact-upload-replay.mjs"),
        str(upstream),
        str(archive),
        change["when"],
        FILES.get(change.get("file", ""), ""),
        cwd=tmp_path,
    )
    assert result.returncode == 0, result.stderr
    observed = json.loads(result.stdout.splitlines()[-1])
    status = "archived"
    if failure := observed.get("failure"):
        if "No files were found with the provided path" in failure:
            status = "no_files"
        elif failure.endswith("does not exist"):
            status = "source_missing"
        else:
            pytest.fail(failure)
    expected = fixture["expected"]
    assert observed["selected"] == sorted(FILES[entry] for entry in fixture["selected"])
    assert status == expected["status"]
    assert observed["calls"] == expected["calls"]
    assert (
        any("ENOENT warning" in warning for warning in observed["warnings"])
        == expected["warned"]
    )

    inspection = ("blocked", False)
    entries = expected["archive"]
    if entries is None:
        assert observed["outputs"] == {}
        assert not archive.exists()
    else:
        assert (
            observed["outputs"]["artifact-digest"]
            == hashlib.sha256(archive.read_bytes()).hexdigest()
        )
        with zipfile.ZipFile(archive) as packaged:
            assert sorted(packaged.namelist()) == sorted(
                FILES[entry] for entry in entries
            )
            assert {name: packaged.read(name) for name in packaged.namelist()} == {
                FILES[entry]: content(entry) for entry in entries
            }
        inspection = inspect_archive(archive, tmp_path, visible=fixture["visible"])
    assert inspection == (expected["inspection"], expected["upload_eligible"])
