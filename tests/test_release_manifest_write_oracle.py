from __future__ import annotations

import json
from collections.abc import Buffer, Callable, Generator
from contextlib import AbstractContextManager, ExitStack, contextmanager
from functools import partial
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import IO, Any, BinaryIO, Literal, NotRequired, TypedDict
from unittest.mock import patch

import pytest
from sbom_fixtures import COMMIT
from test_release_checksum_oracle import release_files
from test_sbom_assembly_oracle import manifest_bytes

from tools import release, sbom

ROOT = Path(__file__).resolve().parents[1]
PREVIOUS = b"previous release manifest\n"
VERSION = "1.2.3"


class Manifest(TypedDict):
    kind: str
    count: NotRequired[int]


class Attempt(TypedDict):
    operation: str
    fault: str
    count: NotRequired[int]


class Observed(TypedDict):
    result: str
    access: str
    file: Manifest


class Fixture(TypedDict):
    schema: int
    mode: str
    id: str
    before: Manifest
    attempt: Attempt
    valid: bool
    expected: Observed
    verify_after: NotRequired[Observed]
    retry: NotRequired[Observed]
    replace_ok: bool
    atomic_expected: Observed
    atomic_verify_after: NotRequired[Observed]
    atomic_retry: NotRequired[Observed]


class ManifestOpenError(OSError):
    """The write open failed before changing the destination."""


class ManifestReadError(OSError):
    """The verifier could not open a regular manifest for reading."""


class ManifestTransferError(OSError):
    """The writer reported an error after emitting some bytes."""


class ManifestCloseError(OSError):
    """The file was closed after storing all bytes, then reported an error."""


class ManifestReplaceError(OSError):
    """Publication of the completed candidate failed."""


class ManifestWriter:
    def __init__(
        self,
        stream: BinaryIO,
        expected: bytes,
        stop_after: int | None,
        *,
        raise_on_short: bool,
    ) -> None:
        self.stream = stream
        self.expected = expected
        self.stop_after = stop_after
        self.raise_on_short = raise_on_short

    def write(self, data: Buffer) -> int:
        assert data == self.expected
        if self.stop_after is not None:
            count = self.stream.write(memoryview(data)[: self.stop_after])
            if self.raise_on_short:
                raise ManifestTransferError
            return count
        return self.stream.write(data)


def cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/release-manifest-write.jsonl"
    rows = map(json.loads, corpus.read_text(encoding="utf-8").splitlines())
    return [pytest.param(row, id=row["id"]) for row in rows]


def altered_manifest(canonical: bytes) -> bytes:
    digit = b"1" if canonical.startswith(b"0") else b"0"
    return digit + canonical[1:]


def materialize_manifest(path: Path, initial: Manifest, canonical: bytes) -> None:
    match initial["kind"]:
        case "absent":
            return
        case "directory":
            path.mkdir()
        case "previous":
            path.write_bytes(PREVIOUS)
        case "altered":
            path.write_bytes(altered_manifest(canonical))
        case "prefix":
            path.write_bytes(canonical[: initial["count"]])
        case unexpected:
            raise AssertionError(unexpected)


def observe_manifest(path: Path, canonical: bytes) -> Manifest:
    if not path.exists():
        return {"kind": "absent"}
    if path.is_dir():
        return {"kind": "directory"}
    data = path.read_bytes()
    if data == PREVIOUS:
        return {"kind": "previous"}
    if data == altered_manifest(canonical):
        return {"kind": "altered"}
    assert data == canonical[: len(data)]
    return {"kind": "prefix", "count": len(data)}


def classify(error: OSError | ValueError, manifest: Path) -> str:
    injected = {
        ManifestOpenError: "open_failed",
        ManifestReadError: "read_failed",
        ManifestTransferError: "transfer_failed",
        ManifestCloseError: "close_failed",
        ManifestReplaceError: "replace_failed",
    }.get(type(error))
    if injected is not None:
        return injected
    match error:
        case IsADirectoryError() | PermissionError():
            if error.filename != str(manifest) or not manifest.is_dir():
                raise error
            return "open_failed"
        case ValueError() if (
            str(error) == "SHA256SUMS does not match the validated release assets"
        ):
            return "mismatch"
        case ValueError() if isinstance(error, json.JSONDecodeError) or str(
            error
        ).startswith("invalid SBOM "):
            return "validation_failed"
        case _:
            raise error


def write_then_replace(manifest: Path, data: Buffer, *, replace_ok: bool) -> int:
    payload = memoryview(data)
    with TemporaryDirectory(dir=manifest.parent) as directory:
        temporary = Path(directory) / manifest.name
        with temporary.open("wb") as stream:
            count = stream.write(payload)
        if count != len(payload):
            raise ManifestTransferError
        if not replace_ok:
            raise ManifestReplaceError
        try:
            temporary.replace(manifest)
        except OSError as error:
            raise ManifestReplaceError from error
    return count


@contextmanager
def write_with_fault(
    manifest: Path,
    canonical: bytes,
    attempt: Attempt,
    open_file: Callable[[Path, Literal["wb"]], BinaryIO],
) -> Generator[ManifestWriter]:
    fault = attempt["fault"]
    stop_after = attempt["count"] if fault in {"transfer", "short"} else None
    with open_file(manifest, "wb") as stream:
        yield ManifestWriter(
            stream, canonical, stop_after, raise_on_short=fault == "transfer"
        )
    if fault == "close":
        raise ManifestCloseError


def run_attempt(
    path: Path,
    canonical: bytes,
    attempt: Attempt,
    *,
    atomic: bool,
    replace_ok: bool = True,
) -> Observed:
    original_open = Path.open
    accesses: list[str] = []
    fault = attempt["fault"]

    def tracked_open(  # noqa: PLR0913, PLR0917 -- Match Path.open's arguments.
        file: Path,
        mode: str = "r",
        buffering: int = -1,
        encoding: str | None = None,
        errors: str | None = None,
        newline: str | None = None,
    ) -> IO[Any] | AbstractContextManager[ManifestWriter]:
        if file.name == path.name and mode == "wb":
            accesses.append("write")
            if fault == "open":
                raise ManifestOpenError
            if fault in {"transfer", "close", "short"}:
                return write_with_fault(file, canonical, attempt, original_open)
        elif file == path and mode == "rb":
            accesses.append("read")
            if fault == "read":
                raise ManifestReadError
        return original_open(file, mode, buffering, encoding, errors, newline)

    verify = attempt["operation"] == "verify"
    status = "verified" if verify else "written"
    with ExitStack() as mocks:
        mocks.enter_context(
            patch.object(Path, "open", autospec=True, side_effect=tracked_open)
        )
        if atomic:
            mocks.enter_context(
                patch.object(
                    Path,
                    "write_bytes",
                    autospec=True,
                    side_effect=partial(write_then_replace, replace_ok=replace_ok),
                )
            )
        try:
            release.checksums(path.parent, VERSION, COMMIT, verify=verify)
        except (OSError, ValueError) as error:
            status = classify(error, path)
    assert len(accesses) <= 1
    return {
        "result": status,
        "access": accesses[0] if accesses else "none",
        "file": observe_manifest(path, canonical),
    }


@pytest.mark.parametrize("fixture", cases())
@pytest.mark.parametrize("atomic", [False, True], ids=["current", "atomic-candidate"])
def test_release_manifest_write_matches_lean(
    tmp_path: Path, fixture: Fixture, *, atomic: bool
) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    directory = tmp_path / "assets"
    files = release_files(directory)
    if not fixture["valid"]:
        (
            directory / sbom.filename(VERSION, "windows-x86_64", "standalone")
        ).write_bytes(b"{")
    inputs: dict[Path, bytes | None] = {asset: asset.read_bytes() for asset in files}
    canonical = manifest_bytes(inputs)
    manifest = directory / "SHA256SUMS"
    materialize_manifest(manifest, fixture["before"], canonical)
    expected = fixture["atomic_expected"] if atomic else fixture["expected"]
    assert (
        run_attempt(
            manifest,
            canonical,
            fixture["attempt"],
            atomic=atomic,
            replace_ok=fixture["replace_ok"],
        )
        == expected
    )
    if "verify_after" in fixture:
        verify: Attempt = {"operation": "verify", "fault": "none"}
        assert run_attempt(manifest, canonical, verify, atomic=atomic) == (
            fixture["atomic_verify_after"] if atomic else fixture["verify_after"]
        )
    if "retry" in fixture:
        retry: Attempt = {"operation": "write", "fault": "none"}
        assert run_attempt(manifest, canonical, retry, atomic=atomic) == (
            fixture["atomic_retry"] if atomic else fixture["retry"]
        )
    assert {asset: asset.read_bytes() for asset in files} == inputs
    assert set(directory.iterdir()) - {manifest} == set(files)
