from __future__ import annotations

import hashlib
import io
import json
import re
import shutil
import sys
import tempfile
from pathlib import Path
from typing import TypedDict

import pytest
from sbom_fixtures import attach_sboms
from test_pypi_release import write_wheel
from test_release import command, release_assets

from tools import pypi_release
from tools.release import checksums
from tools.release_staging import artifact_directory_lock

ROOT = Path(__file__).resolve().parents[1]


def test_release_operations_share_a_lock_across_temp_directories(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    directory = tmp_path / "dist"
    owner_temp = tmp_path / "owner-temp"
    contender_temp = tmp_path / "contender-temp"
    for path in (directory, owner_temp, contender_temp):
        path.mkdir()
    monkeypatch.setattr(tempfile, "tempdir", str(owner_temp))
    for variable in ("TMPDIR", "TEMP", "TMP"):
        monkeypatch.setenv(variable, str(contender_temp))

    script = """\
import sys
from pathlib import Path
from tools.release_staging import artifact_directory_lock

try:
    with artifact_directory_lock(Path(sys.argv[1]), purpose="wheel staging"):
        pass
except BlockingIOError:
    sys.exit(17)
"""
    with artifact_directory_lock(directory, purpose="checksum"):
        blocked = command(sys.executable, "-c", script, str(directory), cwd=ROOT)
        assert blocked.returncode == 17, blocked.stderr
    retry = command(sys.executable, "-c", script, str(directory), cwd=ROOT)
    assert retry.returncode == 0, retry.stderr
    assert list(directory.iterdir()) == []


class Manifest(TypedDict, total=False):
    kind: str
    contents: str


class Fixture(TypedDict):
    schema: int
    mode: str
    id: str
    assets: dict[str, str]
    input: Manifest
    corrupt_download: bool
    github: bool
    pypi: str


class ChecksumStream(TypedDict):
    wire: list[int]
    chunk_bytes: int
    approval: str


class ChecksumStreamFixture(TypedDict):
    stream: ChecksumStream
    expected: dict[str, str] | str


def checksum_cases(section: str = "input") -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/release-checksum.jsonl"
    cases = [
        json.loads(line)
        for line in corpus.read_text(encoding="utf-8").split("\n")
        if line
    ]
    return [pytest.param(case, id=case["id"]) for case in cases if section in case]


@pytest.mark.parametrize("fixture", checksum_cases("stream"))
def test_pypi_checksum_stream_matches_lean(
    fixture: ChecksumStreamFixture, monkeypatch: pytest.MonkeyPatch
) -> None:
    plan = fixture["stream"]
    wire = bytes(plan["wire"])
    sha256 = hashlib.sha256(wire).hexdigest()
    approved = {
        "none": None,
        "matching": sha256,
        "mismatch": ("1" if sha256[0] == "0" else "0") + sha256[1:],
    }[plan["approval"]]
    monkeypatch.setattr(pypi_release, "MANIFEST_READ_CHUNK", plan["chunk_bytes"])
    with io.BytesIO(wire) as stream:
        expected = fixture["expected"]
        if isinstance(expected, dict):
            assert pypi_release.read_wheel_checksums(stream, approved) == expected
        else:
            error, message = {
                "wrong_digest": (
                    ValueError,
                    "differs from the published release manifest",
                ),
                "undecodable": (UnicodeDecodeError, "utf-8"),
                "invalid_rows": (ValueError, "invalid or duplicate SHA256SUMS entry"),
            }[expected]
            with pytest.raises(error, match=message):
                pypi_release.read_wheel_checksums(stream, approved)
        assert stream.tell() == len(wire)


def manifest_bytes(manifest: Manifest, digests: dict[str, str]) -> bytes | None:
    match manifest["kind"]:
        case "absent":
            return None
        case "undecodable":
            return b"\xff"
        case "text":
            token_pattern = re.compile("|".join(map(re.escape, digests)))
            return token_pattern.sub(
                lambda match: digests[match[0]], manifest["contents"]
            ).encode("utf-8")
        case _:
            pytest.fail(f"unsupported manifest input {manifest['kind']}")


def release_files(directory: Path, *, standalone: Path | None = None) -> list[Path]:
    directory.mkdir()
    assets = release_assets(directory)
    if standalone is not None:
        destination = directory / standalone.name
        assert destination in assets
        shutil.copyfile(standalone, destination)
    for asset in assets:
        if asset.suffix == ".whl":
            write_wheel(asset)
    return [*assets, *attach_sboms(assets)]


def validate_downloaded_wheels(
    tmp_path: Path, wheels: list[Path], fixture: Fixture, manifest: bytes | None
) -> None:
    download = tmp_path / "download"
    download.mkdir()
    for wheel in wheels:
        shutil.copyfile(wheel, download / wheel.name)
    if fixture["corrupt_download"]:
        with (download / wheels[0].name).open("ab") as changed:
            changed.write(b"bad transfer")
    if manifest is not None:
        (download / "SHA256SUMS").write_bytes(manifest)
    release_json = tmp_path / "release.json"
    release_json.write_text(
        json.dumps({"tagName": "v1.2.3", "isDraft": False, "isPrerelease": False})
    )
    output = tmp_path / "dist"
    result = command(
        sys.executable,
        "-X",
        "utf8",
        "-m",
        "tools.pypi_release",
        "--tag",
        "v1.2.3",
        "--release-json",
        str(release_json),
        "--assets",
        str(download),
        "--output",
        str(output),
        cwd=ROOT,
    )
    if fixture["pypi"] == "accepted":
        assert result.returncode == 0, result.stderr
        assert {file.name: file.read_bytes() for file in output.iterdir()} == {
            wheel.name: wheel.read_bytes() for wheel in wheels
        }
    else:
        diagnostics = {
            "absent": "FileNotFoundError",
            "undecodable": "UnicodeDecodeError",
            "invalid_rows": "invalid or duplicate SHA256SUMS entry",
            "wrong_inventory": "SHA256SUMS wheel entries do not match",
            "wrong_digest": "checksum mismatch:",
        }
        assert result.returncode != 0, result.stdout
        assert diagnostics[fixture["pypi"]] in result.stderr
        assert not output.exists()


@pytest.mark.parametrize("fixture", checksum_cases())
def test_release_checksum_manifest_matches_lean(
    tmp_path: Path, fixture: Fixture
) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    directory = tmp_path / "assets"
    files = release_files(directory)
    assert {file.name for file in files} == set(fixture["assets"])
    tokens = {
        fixture["assets"][file.name]: hashlib.sha256(file.read_bytes()).hexdigest()
        for file in files
    }
    manifest = manifest_bytes(fixture["input"], tokens)
    checksum_file = directory / "SHA256SUMS"
    if fixture["id"] == "canonical":
        checksums(directory, "1.2.3", "a" * 40)
        assert checksum_file.read_bytes() == manifest
    elif manifest is not None:
        checksum_file.write_bytes(manifest)
    if fixture["github"]:
        checksums(directory, "1.2.3", "a" * 40, verify=True)
    else:
        with pytest.raises(ValueError, match="SHA256SUMS does not match"):
            checksums(directory, "1.2.3", "a" * 40, verify=True)
    if manifest is None:
        assert not checksum_file.exists()
    else:
        assert checksum_file.read_bytes() == manifest
    wheels = sorted(file for file in files if file.suffix == ".whl")
    validate_downloaded_wheels(tmp_path, wheels, fixture, manifest)
