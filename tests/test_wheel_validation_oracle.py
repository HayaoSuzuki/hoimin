from __future__ import annotations

import json
import re
import zipfile
from pathlib import Path
from typing import TypedDict

import pytest
from test_pypi_release import PLATFORMS, write_checksums
from wheel_smoke import validate_wheel_metadata, wheel_metadata

from tools.pypi_release import prepare_wheels

ROOT = Path(__file__).resolve().parents[1]
CRC_FIXTURE_BYTES = b"stored member for the CRC fixture"


class Payload(TypedDict, total=False):
    kind: str
    headers: list[tuple[str, str]]
    name: str
    style: str


class Entry(TypedDict):
    path: str
    payload: Payload


class Wheel(TypedDict):
    digest_ok: bool
    smoke_ok: bool
    entries: list[Entry] | None


class Reason(TypedDict, total=False):
    kind: str
    item: str


class Expected(TypedDict, total=False):
    kind: str
    index: int
    reason: Reason


class Fixture(TypedDict):
    schema: int
    mode: str
    id: str
    wheels: list[Wheel]
    expected: Expected


def wheel_cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/wheel-validation.jsonl"
    cases = [
        json.loads(line) for line in corpus.read_text(encoding="utf-8").splitlines()
    ]
    return [pytest.param(case, id=case["id"]) for case in cases]


def license_bytes(name: str, style: str) -> bytes:
    reference = (ROOT / name).read_bytes().replace(b"\r\n", b"\n")
    assert b"\r" not in reference
    assert b"\n" in reference
    return {
        "lf": reference,
        "crlf": reference.replace(b"\n", b"\r\n"),
        "cr": reference.replace(b"\n", b"\r"),
        "modified": b"changed fixture license\n",
    }[style]


def payload_bytes(payload: Payload) -> bytes:
    match payload["kind"]:
        case "headers":
            text = "".join(f"{name}: {value}\n" for name, value in payload["headers"])
            return (text + "\nWheel validation fixture\n").encode("utf-8")
        case "undecodable":
            return b"\xff"
        case "read_error":
            return CRC_FIXTURE_BYTES
        case "license":
            return license_bytes(payload["name"], payload["style"])
        case "other":
            return b"unrelated archive entry\n"
        case _:
            pytest.fail(f"unsupported member content {payload['kind']}")


def write_fixture_wheel(path: Path, wheel: Wheel) -> None:
    entries = wheel["entries"]
    if entries is None:
        path.write_bytes(b"unreadable fixture archive")
        return
    with zipfile.ZipFile(path, "w") as archive:
        for entry in entries:
            archive.writestr(entry["path"], payload_bytes(entry["payload"]))
    if any(entry["payload"]["kind"] == "read_error" for entry in entries):
        contents = path.read_bytes()
        assert contents.count(CRC_FIXTURE_BYTES) == 1
        # A stored member's bytes can change without updating its directory CRC.
        path.write_bytes(
            contents.replace(CRC_FIXTURE_BYTES, b"X" + CRC_FIXTURE_BYTES[1:], 1)
        )


def assert_smoke_metadata(path: Path, *, expected: bool) -> None:
    if expected:
        validate_wheel_metadata(wheel_metadata(path))
    else:
        with pytest.raises((AssertionError, zipfile.BadZipFile, UnicodeDecodeError)):
            validate_wheel_metadata(wheel_metadata(path))


def modify_digest_rows(assets: Path, corrupt: set[str]) -> None:
    manifest = assets / "SHA256SUMS"
    lines = manifest.read_text().splitlines()
    updated = []
    for row in lines:
        digest, name = row.split("  ", maxsplit=1)
        if name in corrupt:
            digit = "1" if digest.startswith("0") else "0"
            digest = digit + digest[1:]
        updated.append(f"{digest}  {name}\n")
    manifest.write_text("".join(updated))


def expected_error(result: Expected, filename: str) -> tuple[type[Exception], str]:
    if result["kind"] == "digest":
        return ValueError, f"checksum mismatch: {filename}"
    assert result["kind"] == "wheel"
    reason = result["reason"]
    item = reason.get("item", "")
    errors: dict[str, tuple[type[Exception], str]] = {
        "bad_zip": (zipfile.BadZipFile, "File is not a zip file"),
        "ambiguous": (ValueError, f"ambiguous wheel metadata: {filename}"),
        "undecodable": (UnicodeDecodeError, "invalid start byte"),
        "unreadable_metadata": (
            zipfile.BadZipFile,
            "Bad CRC-32 for file 'hoimin-1.2.3.dist-info/METADATA'",
        ),
        "header": (ValueError, f"unexpected {item} in {filename}"),
        "missing_license": (KeyError, f"hoimin-1.2.3.dist-info/licenses/{item}"),
        "unreadable_license": (
            zipfile.BadZipFile,
            f"Bad CRC-32 for file 'hoimin-1.2.3.dist-info/licenses/{item}'",
        ),
        "wrong_license": (ValueError, f"unexpected license text in {filename}: {item}"),
        "declarations": (ValueError, f"missing license declarations in {filename}"),
    }
    return errors[reason["kind"]]


@pytest.mark.filterwarnings("ignore:Duplicate name:UserWarning")
@pytest.mark.parametrize("fixture", wheel_cases())
def test_wheel_validation_batch_matches_lean(tmp_path: Path, fixture: Fixture) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    assets = tmp_path / "assets"
    assets.mkdir()
    filenames = sorted(
        f"hoimin-1.2.3-py3-none-{platform}.whl" for platform in PLATFORMS
    )
    corrupt = set()
    for filename, wheel in zip(filenames, fixture["wheels"], strict=True):
        path = assets / filename
        write_fixture_wheel(path, wheel)
        assert_smoke_metadata(path, expected=wheel["smoke_ok"])
        if not wheel["digest_ok"]:
            corrupt.add(filename)
    write_checksums(assets)
    modify_digest_rows(assets, corrupt)
    release = tmp_path / "release.json"
    release.write_text(
        json.dumps({"tagName": "v1.2.3", "isDraft": False, "isPrerelease": False})
    )
    output = tmp_path / "dist"
    expected = fixture["expected"]
    if expected["kind"] == "ready":
        prepare_wheels("v1.2.3", release, assets, output)
        assert {path.name: path.read_bytes() for path in output.iterdir()} == {
            name: (assets / name).read_bytes() for name in filenames
        }
    else:
        exception, diagnostic = expected_error(expected, filenames[expected["index"]])
        with pytest.raises(exception, match=re.escape(diagnostic)):
            prepare_wheels("v1.2.3", release, assets, output)
        assert not output.exists()
