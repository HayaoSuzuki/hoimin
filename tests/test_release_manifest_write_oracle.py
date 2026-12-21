from __future__ import annotations

import builtins
import io
import json
import os
import subprocess
import sys
from collections.abc import Buffer, Callable, Generator
from contextlib import AbstractContextManager, ExitStack, contextmanager
from enum import Enum
from pathlib import Path
from typing import IO, Any, BinaryIO, Literal, NotRequired, TypedDict, cast
from unittest.mock import patch

import pytest
from sbom_fixtures import COMMIT
from test_release import command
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
    replace_ok: bool
    atomic_expected: Observed
    atomic_verify_after: NotRequired[Observed]
    atomic_retry: NotRequired[Observed]


class RecoveryState(TypedDict):
    file: Manifest
    stage: Literal["absent", "marked", "draft"]


class RecoveryFixture(TypedDict):
    cut: Literal["after-marker", "before-replace", "after-replace"]
    before: Manifest
    after_exit: RecoveryState
    verified: bool
    after_verify: RecoveryState
    after_retry: RecoveryState


class ProbeFileKind(Enum):
    """File forms used by the manifest readback model."""

    REGULAR = "regular"
    LINKED_REGULAR = "linked_regular"
    ABSENT = "absent"
    DIRECTORY = "directory"


class ProbeFile(TypedDict):
    kind: str
    data: NotRequired[list[int]]


class ProbeFixture(TypedDict):
    schema: int
    input: list[int]
    file: ProbeFile
    result: Literal["equal", "mismatch"]
    requested: int | None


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


def cases(
    name: str = "release-manifest-write", *, readback: bool = False
) -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus" / f"{name}.jsonl"
    rows = map(json.loads, corpus.read_text(encoding="utf-8").splitlines())
    return [
        pytest.param(row, id=row["id"])
        for row in rows
        if (row.get("mode") == "readback") == readback
    ]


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
        case IsADirectoryError() | PermissionError() if (
            error.filename2 == str(manifest) and manifest.is_dir()
        ):
            return "replace_failed"
        case OSError() if str(error) == "short write while staging SHA256SUMS":
            return "transfer_failed"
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


def attempt_result(path: Path, operation: str) -> str:
    verify = operation == "verify"
    try:
        release.checksums(path.parent, VERSION, COMMIT, verify=verify)
    except (OSError, ValueError) as error:
        return classify(error, path)
    return "verified" if verify else "written"


def run_attempt(
    path: Path,
    canonical: bytes,
    attempt: Attempt,
    *,
    replace_ok: bool = True,
) -> Observed:
    original_open = Path.open
    original_replace = Path.replace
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
        return original_open(file, mode, buffering, encoding, errors, newline)

    original_checksum_open = release.open_release_file

    def tracked_checksum_open(file: Path) -> AbstractContextManager[BinaryIO]:
        if file == path:
            accesses.append("read")
            if fault == "read":
                raise ManifestReadError
        return original_checksum_open(file)

    def tracked_replace(candidate: Path, target: Path) -> Path:
        assert target == path
        assert candidate != path
        assert candidate.is_relative_to(path.parent)
        assert candidate.read_bytes() == canonical
        if not replace_ok:
            raise ManifestReplaceError
        return original_replace(candidate, target)

    with ExitStack() as mocks:
        mocks.enter_context(
            patch.object(Path, "open", autospec=True, side_effect=tracked_open)
        )
        mocks.enter_context(
            patch.object(release, "open_release_file", tracked_checksum_open)
        )
        mocks.enter_context(
            patch.object(Path, "replace", autospec=True, side_effect=tracked_replace)
        )
        status = attempt_result(path, attempt["operation"])
    (access,) = accesses or ["none"]
    return {
        "result": status,
        "access": access,
        "file": observe_manifest(path, canonical),
    }


@pytest.mark.parametrize("fixture", cases())
def test_release_manifest_write_matches_lean(tmp_path: Path, fixture: Fixture) -> None:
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
    assert (
        run_attempt(
            manifest,
            canonical,
            fixture["attempt"],
            replace_ok=fixture["replace_ok"],
        )
        == fixture["atomic_expected"]
    )
    if "atomic_verify_after" in fixture:
        verify: Attempt = {"operation": "verify", "fault": "none"}
        assert (
            run_attempt(manifest, canonical, verify) == fixture["atomic_verify_after"]
        )
    if "atomic_retry" in fixture:
        retry: Attempt = {"operation": "write", "fault": "none"}
        assert run_attempt(manifest, canonical, retry) == fixture["atomic_retry"]
    assert {asset: asset.read_bytes() for asset in files} == inputs
    assert set(directory.iterdir()) - {manifest} == set(files)


def observe_recovery(manifest: Path, canonical: bytes) -> RecoveryState:
    stage = manifest.parent / release.CHECKSUM_STAGE
    state: RecoveryState = {
        "file": observe_manifest(manifest, canonical),
        "stage": "absent",
    }
    if stage.exists():
        candidate = stage / manifest.name
        marker = stage / release.CHECKSUM_STAGE_MARKER
        assert marker.read_bytes() == b""
        if candidate.exists():
            assert candidate.read_bytes() == canonical
            assert set(stage.iterdir()) == {marker, candidate}
            state["stage"] = "draft"
        else:
            assert set(stage.iterdir()) == {marker}
            state["stage"] = "marked"
    return state


@pytest.mark.parametrize("fixture", cases("release-manifest-recovery"))
def test_checksum_process_exit_matches_lean(
    tmp_path: Path, fixture: RecoveryFixture
) -> None:
    directory = tmp_path / "assets"
    files = release_files(directory)
    canonical = manifest_bytes({asset: asset.read_bytes() for asset in files})
    manifest = directory / release.CHECKSUM_NAME
    materialize_manifest(manifest, fixture["before"], canonical)

    crashed = command(
        sys.executable,
        "-c",
        """\
import os
import sys
from pathlib import Path
from unittest.mock import patch

from tools import release

directory, version, commit, cut = sys.argv[1:]
candidate = Path(directory) / release.CHECKSUM_STAGE / release.CHECKSUM_NAME
replace = Path.replace

def exit_before_write(draft, _data):
    assert draft == candidate
    os._exit(74)

def replace_or_exit(draft, target):
    assert draft == candidate
    if cut == "after-replace":
        replace(draft, target)
    os._exit(74)

if cut == "after-marker":
    method, fault = "write_bytes", exit_before_write
else:
    method, fault = "replace", replace_or_exit
with patch.object(Path, method, autospec=True, side_effect=fault):
    release.checksums(Path(directory), version, commit)
""",
        str(directory),
        VERSION,
        COMMIT,
        fixture["cut"],
        cwd=ROOT,
    )

    assert crashed.returncode == 74, crashed.stderr
    assert observe_recovery(manifest, canonical) == fixture["after_exit"]
    if fixture["verified"]:
        assert release.checksums(directory, VERSION, COMMIT, verify=True) == canonical
    else:
        with pytest.raises(ValueError, match="SHA256SUMS does not match"):
            release.checksums(directory, VERSION, COMMIT, verify=True)
    assert observe_recovery(manifest, canonical) == fixture["after_verify"]
    assert release.checksums(directory, VERSION, COMMIT) == canonical
    assert observe_recovery(manifest, canonical) == fixture["after_retry"]
    assert set(directory.iterdir()) - {manifest} == set(files)


def test_checksum_staging_refuses_an_unowned_directory(tmp_path: Path) -> None:
    directory = tmp_path / "assets"
    release_files(directory)
    stage = directory / release.CHECKSUM_STAGE
    stage.mkdir()
    unrelated = stage / "notes"
    unrelated.write_bytes(b"unrelated content")
    manifest = directory / release.CHECKSUM_NAME
    manifest.write_bytes(PREVIOUS)

    with pytest.raises(ValueError, match="missing checksum staging marker"):
        release.checksums(directory, VERSION, COMMIT)

    assert unrelated.read_bytes() == b"unrelated content"
    assert manifest.read_bytes() == PREVIOUS


def test_checksum_write_rejects_a_same_size_readback_mismatch(tmp_path: Path) -> None:
    directory = tmp_path / "assets"
    release_files(directory)
    manifest = directory / release.CHECKSUM_NAME
    manifest.write_bytes(PREVIOUS)
    write_bytes = Path.write_bytes

    def save_altered(path: Path, data: bytes) -> int:
        assert path == directory / release.CHECKSUM_STAGE / release.CHECKSUM_NAME
        return write_bytes(path, altered_manifest(data))

    with (
        patch.object(Path, "write_bytes", autospec=True, side_effect=save_altered),
        pytest.raises(OSError, match="staged SHA256SUMS differs"),
    ):
        release.checksums(directory, VERSION, COMMIT)

    assert manifest.read_bytes() == PREVIOUS
    assert not (directory / release.CHECKSUM_STAGE).exists()


def track_checksum_read_requests(
    path: Path, monkeypatch: pytest.MonkeyPatch, limit: int
) -> list[int]:
    original_open = cast("Callable[..., BinaryIO]", builtins.open)
    requests: list[int] = []

    def bounded_open(file: Path, *args: object, **kwargs: object) -> BinaryIO:
        source = original_open(file, *args, **kwargs)
        if file == path:
            read = source.read

            def probe(size: int = -1) -> bytes:
                assert 0 < size <= limit
                requests.append(size)
                return read(size)

            monkeypatch.setattr(source, "read", probe)
        return source

    monkeypatch.setattr(io, "open", bounded_open)
    monkeypatch.setattr(builtins, "open", bounded_open)
    return requests


@pytest.mark.parametrize("fixture", cases(readback=True))
def test_manifest_verification_readback_matches_lean(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, fixture: ProbeFixture
) -> None:
    assert fixture["schema"] == 1
    path = tmp_path / release.CHECKSUM_NAME
    file = fixture["file"]
    match ProbeFileKind(file["kind"]):
        case ProbeFileKind.ABSENT:
            assert not path.exists()
        case ProbeFileKind.REGULAR:
            path.write_bytes(bytes(file["data"]))
        case ProbeFileKind.LINKED_REGULAR:
            if os.name == "nt":
                pytest.skip("creating symlinks on Windows requires extra privileges")
            target = tmp_path / "target"
            target.write_bytes(bytes(file["data"]))
            path.symlink_to(target)
        case ProbeFileKind.DIRECTORY:
            path.mkdir()
    expected = bytes(fixture["input"])
    requests = track_checksum_read_requests(path, monkeypatch, len(expected) + 1)
    if fixture["result"] == "equal":
        release.verify_checksum_file(path, expected)
    else:
        with pytest.raises(
            ValueError, match="does not match the validated release assets"
        ):
            release.verify_checksum_file(path, expected)
    requested = fixture["requested"]
    assert requests == ([] if requested is None else [requested])


@pytest.mark.parametrize("extra", [b"", b"x" * (256 * 1024)])
def test_manifest_verification_reads_only_the_expected_bytes_and_one_extra(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, extra: bytes
) -> None:
    path = tmp_path / release.CHECKSUM_NAME
    path.write_bytes(PREVIOUS + extra)
    requests = track_checksum_read_requests(path, monkeypatch, len(PREVIOUS) + 1)
    if extra:
        with pytest.raises(
            ValueError, match="does not match the validated release assets"
        ):
            release.verify_checksum_file(path, PREVIOUS)
    else:
        release.verify_checksum_file(path, PREVIOUS)
    assert requests == [len(PREVIOUS) + 1]


@pytest.mark.skipif(not hasattr(os, "mkfifo"), reason="named pipes require mkfifo")
def test_manifest_verification_rejects_fifo_replaced_after_preflight(
    tmp_path: Path,
) -> None:
    path = tmp_path / release.CHECKSUM_NAME
    path.write_bytes(PREVIOUS)
    script = """\
import os
import sys
from pathlib import Path
from tools import release

path = Path(sys.argv[1])
is_file = Path.is_file

def replace_after_check(candidate):
    regular = is_file(candidate)
    if candidate == path and regular:
        path.unlink()
        os.mkfifo(path)
    return regular

Path.is_file = replace_after_check
try:
    release.verify_checksum_file(path, b"previous release manifest\\n")
except ValueError as error:
    assert "does not match the validated release assets" in str(error)
else:
    raise AssertionError("FIFO unexpectedly accepted")
"""
    completed = subprocess.run(  # noqa: S603 -- Fixed script and path within the test directory.
        [sys.executable, "-c", script, str(path)],
        cwd=ROOT,
        capture_output=True,
        text=True,
        check=False,
        timeout=4,
    )
    assert completed.returncode == 0, completed.stderr
    assert path.is_fifo()
