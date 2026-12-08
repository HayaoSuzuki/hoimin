from __future__ import annotations

import hashlib
import json
import os
import zipfile
from email.message import Message
from pathlib import Path
from typing import TypedDict
from urllib.error import HTTPError

import pytest
import yaml
from test_pypi_index_verification_oracle import (
    CONTENTS,
    NAMES,
    TAG,
    IndexName,
    IndexReplay,
)
from test_pypi_propagation_oracle import NORMAL
from test_pypi_publication_oracle import invoke_release_cli, upload_eligible
from test_release import command

from tools import pypi_provenance
from tools.release_policy import RELEASE_PLATFORMS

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
    visible: bool
    expected: Expected
    with_upload_layout_check: str


def cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/pypi-artifact-handoff.jsonl"
    rows = map(json.loads, corpus.read_text(encoding="utf-8").splitlines())
    return [pytest.param(row, id=row["id"]) for row in rows]


def write_archive(path: Path, layout: str) -> dict[str, bytes]:
    omitted, extra = {
        "complete": ((), ()),
        "missing_wheel": (("wheel:2",), ()),
        "missing_attestation": (("attestation:2",), ()),
        "wrong_platform": (("wheel:2", "attestation:2"), ("wheel:3", "attestation:3")),
        "extra_distribution": ((), ("unexpected",)),
    }[layout]
    payload = {
        FILES[entry]: CONTENTS["original"] if entry.startswith("wheel:") else b"{}"
        for entry in (*STAGED_FILES, *extra)
        if entry not in omitted
    }
    with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        for name, content in payload.items():
            archive.writestr(name, content)
    return payload


def test_release_pypi_jobs_download_the_named_archive_with_default_validation() -> None:
    path = ROOT / ".github/workflows/release.yml"
    jobs = yaml.safe_load(path.read_text(encoding="utf-8"))["jobs"]
    for index in ("testpypi", "pypi"):
        for job in (index + "-inspect", index + "-publish", index):
            download = next(
                step
                for step in jobs[job]["steps"]
                if step.get("uses", "").startswith("actions/download-artifact@")
            )
            assert download["uses"] == f"actions/download-artifact@{ACTION_SHA}"
            assert download["with"] == {
                "name": "${{ needs.pypi-prepare.outputs.artifact }}",
                "path": "dist",
            }
            assert not download.get("continue-on-error", False)
            assert not jobs[job].get("continue-on-error", False)


def inspect_download(
    directory: Path,
    tmp_path: Path,
    patch: pytest.MonkeyPatch,
    *,
    visible: bool,
    index: IndexName,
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

    def fetch(url: str) -> dict[str, object]:
        if url == f"{replay.base}/pypi/hoimin/{TAG[1:]}/json" and not visible:
            raise HTTPError(url, 404, "Not Found", Message(), None)
        return replay.fetch_json(url)

    output = tmp_path / "inspection-outputs"
    with patch.context() as cli_patch:
        replay.instrument(cli_patch)
        cli_patch.setattr(pypi_provenance, "fetch_json", fetch)
        cli_patch.chdir(directory.parent)
        cli_patch.setenv("GITHUB_OUTPUT", str(output))
        try:
            invoke_release_cli(cli_patch, step, index, "inspect")
        except ValueError as error:
            if str(error) != "Expected 3 staged wheels":
                raise
            assert not output.exists()
            return "staged_wheel_count", False
    published = output.read_text(encoding="utf-8")
    inspection = {"published=true\n": "verified", "published=false\n": "absent"}
    eligible = upload_eligible(inspect, publisher["steps"], published)
    return inspection[published], eligible


class InvalidUploadLayoutError(ValueError):
    """The proposed inspection rule refused the staged inventory."""


def inspect_with_upload_layout_check(
    directory: Path,
    tmp_path: Path,
    patch: pytest.MonkeyPatch,
    *,
    visible: bool,
    index: IndexName,
) -> str:
    verify = pypi_provenance.verify_with_propagation

    def check_layout(
        index: str, tag: str, commit: str, directory: Path, *, allow_missing: bool
    ) -> bool:
        published = verify(index, tag, commit, directory, allow_missing=allow_missing)
        if allow_missing and not published:
            wheels = {
                f"hoimin-{tag[1:]}-py3-none-{platform.published_wheel_tag}.whl"
                for platform in RELEASE_PLATFORMS
            }
            expected = wheels | {name + ".slsa.attestation" for name in wheels}
            paths = list(directory.iterdir())
            if {path.name for path in paths} != expected or any(
                not path.is_file() for path in paths
            ):
                raise InvalidUploadLayoutError
        return published

    tmp_path.mkdir()
    with patch.context() as context:
        context.setattr(pypi_provenance, "verify_with_propagation", check_layout)
        try:
            observed, _ = inspect_download(
                directory, tmp_path, context, visible=visible, index=index
            )
        except InvalidUploadLayoutError:
            assert not (tmp_path / "inspection-outputs").exists()
            observed = "invalid_upload_layout"
    return observed


def assert_handoff(  # noqa: PLR0913 -- Keep the replay inputs separate.
    fixture: Fixture,
    tmp_path: Path,
    patch: pytest.MonkeyPatch,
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
            destination, tmp_path, patch, visible=fixture["visible"], index=index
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
    guarded = (
        inspect_with_upload_layout_check(
            destination,
            tmp_path / "guarded",
            patch,
            visible=fixture["visible"],
            index=index,
        )
        if transfer["download"] == "downloaded"
        else "blocked"
    )
    assert guarded == fixture["with_upload_layout_check"]


@pytest.mark.parametrize("fixture", cases())
@pytest.mark.parametrize("index", ["testpypi", "pypi"])
def test_pypi_inspection_after_archive_delivery_matches_lean(
    fixture: Fixture, tmp_path: Path, monkeypatch: pytest.MonkeyPatch, index: IndexName
) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    archive = tmp_path / "release.zip"
    destination = tmp_path / "dist"
    payload = write_archive(archive, fixture["layout"])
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
    assert_handoff(fixture, tmp_path, monkeypatch, payload, transfer, index=index)


@pytest.mark.parametrize("fixture", cases())
def test_pinned_artifact_download_and_inspection_match_lean(
    fixture: Fixture, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    configured = os.environ.get("HOIMIN_ARTIFACT_REPLAY_ROOT", "")
    if not configured:
        pytest.skip("fixed artifact action and SDK required for the upstream replay")
    upstream = Path(configured).resolve()
    for filename, digest in UPSTREAM_SOURCES.items():
        assert hashlib.sha256((upstream / filename).read_bytes()).hexdigest() == digest
    manifest = upstream / "node_modules/@actions/artifact/package.json"
    assert json.loads(manifest.read_text(encoding="utf-8"))["version"] == SDK_VERSION
    archive = tmp_path / "release.zip"
    destination = tmp_path / "dist"
    payload = write_archive(archive, fixture["layout"])
    result = command(
        "node",
        str(ROOT / "tests/fixtures/pypi-artifact-download-replay.mjs"),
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
    assert_handoff(fixture, tmp_path, monkeypatch, payload, transfer, index="testpypi")
