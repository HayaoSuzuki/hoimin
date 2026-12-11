from __future__ import annotations

import io
import json
import re
import zipfile
from email.parser import Parser
from pathlib import Path
from typing import TypedDict, override

import pytest
from test_pypi_release import PLATFORMS, write_checksums
from wheel_smoke import EXPECTED_WHEEL_METADATA, validate_wheel_metadata, wheel_metadata

from tools.pypi_release import (
    LICENSE_FILES,
    license_matches,
    prepare_wheels,
    validate_wheel,
)
from tools.wheel_metadata import read_metadata

ROOT = Path(__file__).resolve().parents[1]
CRC_FIXTURE_BYTES = b"stored member for the CRC fixture"
METADATA_PATH = "hoimin-1.2.3.dist-info/METADATA"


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


class StreamPlan(TypedDict):
    lines: list[str]
    crc_ok: bool
    utf8_ok: bool


class StreamFixture(TypedDict):
    stream: StreamPlan
    expected: list[str] | str


class LicensePlan(TypedDict):
    chunks: list[list[int]]
    reference: list[int]


class LicenseFixture(TypedDict):
    license_stream: LicensePlan
    expected: bool


def wheel_cases(section: str = "wheels") -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/wheel-validation.jsonl"
    cases = [
        json.loads(line) for line in corpus.read_text(encoding="utf-8").splitlines()
    ]
    return [pytest.param(case, id=case["id"]) for case in cases if section in case]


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


def write_description_wheel(
    path: Path, body: bytes, *, compression: int, license_override: bytes | None = None
) -> None:
    lines = [
        "Metadata-Version: 2.4",
        "Name: hoimin",
        "Version: 1.2.3",
        f"Requires-Python: {EXPECTED_WHEEL_METADATA.requires_python}",
        f"License-Expression: {EXPECTED_WHEEL_METADATA.license_expression}",
        *(f"License-File: {name}" for name in LICENSE_FILES),
        *(
            f"Project-URL: {url}"
            for url in (EXPECTED_WHEEL_METADATA.project_urls or [])
        ),
    ]
    with zipfile.ZipFile(path, "w", compression=compression) as archive:
        archive.writestr(
            METADATA_PATH, ("\r\n".join(lines) + "\r\n\r\n").encode() + body
        )
        for name in LICENSE_FILES:
            content = (
                license_override
                if name == LICENSE_FILES[0] and license_override is not None
                else license_bytes(name, "lf")
            )
            archive.writestr(f"hoimin-1.2.3.dist-info/licenses/{name}", content)


@pytest.mark.parametrize("consumer", ["smoke", "pypi"])
def test_reads_metadata_description_without_requesting_the_whole_member(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, consumer: str
) -> None:
    path = tmp_path / "hoimin-1.2.3-py3-none-any.whl"
    write_description_wheel(
        path, b"x" * (3 * 64 * 1024), compression=zipfile.ZIP_DEFLATED
    )
    read = zipfile.ZipExtFile.read

    def bounded_read(member: zipfile.ZipExtFile, size: int = -1) -> bytes:
        if member.name == METADATA_PATH:
            assert size >= 0
        return read(member, size)

    monkeypatch.setattr(zipfile.ZipExtFile, "read", bounded_read)
    if consumer == "smoke":
        validate_wheel_metadata(wheel_metadata(path))
    else:
        validate_wheel(path, "1.2.3")


@pytest.mark.parametrize("corrupt_crc", [False, True])
def test_reading_description_preserves_utf8_and_crc_checks(
    tmp_path: Path, *, corrupt_crc: bool
) -> None:
    path = tmp_path / "hoimin-1.2.3-py3-none-any.whl"
    marker = b"end of metadata description"
    body = b"x" * (2 * 64 * 1024) + b"\xff" + b"y" * (2 * 64 * 1024) + marker
    write_description_wheel(path, body, compression=zipfile.ZIP_STORED)
    if corrupt_crc:
        path.write_bytes(path.read_bytes().replace(marker, b"!" + marker[1:], 1))
        error, message = zipfile.BadZipFile, "Bad CRC-32"
    else:
        error, message = UnicodeDecodeError, "invalid start byte"
    with pytest.raises(error, match=message):
        wheel_metadata(path)
    with pytest.raises(error, match=message):
        validate_wheel(path, "1.2.3")


@pytest.mark.parametrize("corrupt_crc", [False, True])
def test_license_mismatch_still_checks_the_zip_crc_in_bounded_reads(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, *, corrupt_crc: bool
) -> None:
    path = tmp_path / "hoimin-1.2.3-py3-none-any.whl"
    marker = b"end of license"
    body = b"wrong license\r\n" * (16 * 1024) + marker
    write_description_wheel(
        path, b"Description", compression=zipfile.ZIP_STORED, license_override=body
    )
    if corrupt_crc:
        path.write_bytes(path.read_bytes().replace(marker, b"!" + marker[1:], 1))
        error, message = zipfile.BadZipFile, "Bad CRC-32.*licenses/LICENSE"
    else:
        error, message = ValueError, "unexpected license text.*LICENSE"
    read = zipfile.ZipExtFile.read

    def bounded_read(member: zipfile.ZipExtFile, size: int = -1) -> bytes:
        if member.name.endswith("/licenses/LICENSE"):
            assert 0 < size <= 64 * 1024
        return read(member, size)

    monkeypatch.setattr(zipfile.ZipExtFile, "read", bounded_read)
    with pytest.raises(error, match=message):
        validate_wheel(path, "1.2.3")


@pytest.mark.parametrize("fixture", wheel_cases("license_stream"))
def test_license_stream_matches_lean_and_whole_buffer_normalization(
    fixture: LicenseFixture,
) -> None:
    plan = fixture["license_stream"]
    chunks = [bytes(chunk) for chunk in plan["chunks"]]
    wire = b"".join(chunks)
    reference = bytes(plan["reference"])
    sizes = iter(map(len, chunks))

    class PlannedReads(io.BytesIO):
        @override
        def read(self, size: int | None = -1, /) -> bytes:
            planned = next(sizes, 0)
            assert size is not None
            assert size >= planned
            return super().read(planned)

    with PlannedReads(wire) as stream:
        actual = license_matches(stream, reference)
        assert stream.tell() == len(wire)
    assert actual == fixture["expected"]
    assert actual == (wire.replace(b"\r\n", b"\n") == reference.replace(b"\r\n", b"\n"))


@pytest.mark.parametrize("fixture", wheel_cases("stream"))
def test_metadata_stream_matches_lean_and_the_full_parser(
    fixture: StreamFixture, tmp_path: Path
) -> None:
    stream = fixture["stream"]
    expected = fixture["expected"]
    path = tmp_path / "metadata.zip"
    wire = "".join(stream["lines"]).encode()
    if not stream["utf8_ok"]:
        wire += b"\xff"
    marker = b"checksum marker"
    if not stream["crc_ok"]:
        wire += marker
    with zipfile.ZipFile(path, "w") as archive:
        archive.writestr(METADATA_PATH, wire)
    if not stream["crc_ok"]:
        path.write_bytes(path.read_bytes().replace(marker, b"!" + marker[1:], 1))

    with zipfile.ZipFile(path) as archive:
        if expected == "bad_crc":
            with pytest.raises(zipfile.BadZipFile, match="Bad CRC-32"):
                read_metadata(archive, METADATA_PATH)
        elif expected == "invalid_utf8":
            with pytest.raises(UnicodeDecodeError, match="invalid start byte"):
                read_metadata(archive, METADATA_PATH)
        else:
            assert isinstance(expected, list)
            parsed = read_metadata(archive, METADATA_PATH)
            assert parsed.items() == Parser().parsestr("".join(expected)).items()
            full = Parser().parsestr(wire.decode())
            assert parsed.items() == full.items()
            if full.is_multipart():
                assert parsed.as_bytes() == full.as_bytes()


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
