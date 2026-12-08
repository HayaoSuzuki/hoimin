from __future__ import annotations

import gzip
import json
import shutil
import sys
import tarfile
import zipfile
from collections.abc import Iterator
from dataclasses import dataclass, field
from pathlib import Path
from typing import BinaryIO, NotRequired, TypedDict

import pytest

from tools import release

ROOT = Path(__file__).resolve().parents[1]
PREVIOUS = b"previous archive"
VERSION = "1.2.3"
INVENTORY = (
    "hoimin",
    "README.md",
    "LICENSE",
    "vendor/ruff_python_parser/LICENSE",
    "licenses/zstandard.txt",
)


class File(TypedDict):
    kind: str
    data: NotRequired[list[int]]


class Archive(TypedDict):
    platform: str
    valid_version: bool
    has_license: bool
    close_ok: bool
    prior: File


class Fixture(TypedDict):
    schema: int
    mode: str
    id: str
    archive: Archive
    wheel_directory: bool
    order: list[str]
    sources: dict[str, File]
    prior_wheels: dict[str, File]
    fail_after: dict[str, int]
    expected: dict[str, object]


class TransferError(OSError):
    """A transfer error after opening the source and destination."""


class ArchiveCloseError(OSError):
    """A ZIP close error reported after writing the central directory."""


def cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/release-wheel-stage.jsonl"
    rows = map(json.loads, corpus.read_text(encoding="utf-8").splitlines())
    return [pytest.param(row, id=row["id"]) for row in rows]


def materialize(path: Path, entry: File) -> None:
    match entry["kind"]:
        case "absent":
            return
        case "directory":
            path.mkdir()
        case "bytes":
            path.write_bytes(bytes(entry["data"]))
        case unexpected:
            raise AssertionError(unexpected)


def observe_file(path: Path) -> File:
    if path.is_dir():
        return {"kind": "directory"}
    if path.is_file():
        return {"kind": "bytes", "data": list(path.read_bytes())}
    return {"kind": "absent"}


@dataclass
class StageReplay:
    root: Path
    fixture: Fixture
    directory: Path = field(init=False)
    wheels: Path = field(init=False)
    archive_path: Path = field(init=False)
    archive_at_scan: bytes | None = field(default=None, init=False)
    attempted: list[str] = field(default_factory=list, init=False)
    scanned: bool = field(default=False, init=False)

    def __post_init__(self) -> None:
        archive = self.fixture["archive"]
        self.directory = self.root / "dist"
        self.wheels = self.root / "target/wheels"
        extension = "zip" if archive["platform"].startswith("windows") else "tar.gz"
        version = VERSION if archive["valid_version"] else "invalid"
        self.archive_path = (
            self.directory / f"hoimin-v{version}-{archive['platform']}.{extension}"
        )
        for name in INVENTORY:
            if name != "LICENSE" or archive["has_license"]:
                source = self.root / name
                source.parent.mkdir(parents=True, exist_ok=True)
                source.write_bytes(name.encode())
        self.directory.mkdir()
        if archive["prior"]["kind"] == "previous":
            self.archive_path.write_bytes(PREVIOUS)
        for name, entry in self.fixture["prior_wheels"].items():
            materialize(self.directory / name, entry)
        if self.fixture["wheel_directory"]:
            self.wheels.mkdir(parents=True)
            (self.wheels / "notes.txt").write_bytes(b"not a candidate")
            (self.wheels / "nested").mkdir()
            (self.wheels / "nested/nested.whl").write_bytes(b"not a direct child")
            for name, entry in self.fixture["sources"].items():
                if entry["kind"] == "absent":
                    (self.wheels / name).write_bytes(b"removed after listing")
                else:
                    materialize(self.wheels / name, entry)

    def observe_calls(self, patch: pytest.MonkeyPatch) -> None:
        glob = Path.glob
        copy = shutil.copyfile

        def ordered_glob(path: Path, pattern: str) -> Iterator[Path]:
            assert path == self.wheels
            assert pattern == "*.whl"
            assert not self.scanned
            self.scanned = True
            self.archive_at_scan = self.archive_path.read_bytes()
            matched = {item.name: item for item in glob(path, pattern)}
            assert matched.keys() == set(self.fixture["order"])
            # The order is a fixture input because the filesystem does not promise one.
            return iter(matched[name] for name in self.fixture["order"])

        def copy_wheel(source: Path, target: Path) -> Path:
            assert self.scanned
            assert source.parent == self.wheels
            assert target == self.directory / source.name
            self.attempted.append(source.name)
            if self.fixture["sources"][source.name]["kind"] == "absent":
                source.unlink()
            return copy(source, target)

        patch.setattr(Path, "glob", ordered_glob)
        patch.setattr(shutil, "copyfile", copy_wheel)

    def inject_errors(self, patch: pytest.MonkeyPatch) -> None:
        if not self.fixture["archive"]["close_ok"]:
            close_zip = zipfile.ZipFile.close

            def close_with_error(archive: zipfile.ZipFile) -> None:
                was_open = archive.fp is not None
                close_zip(archive)
                if was_open:
                    raise ArchiveCloseError

            patch.setattr(zipfile.ZipFile, "close", close_with_error)

        if self.fixture["fail_after"]:
            # Copyfile still opens and closes the real files. Use its buffered
            # transfer path so the fault has the same position on each host.
            transfer = shutil.copyfileobj

            def transfer_with_error(
                source: BinaryIO, target: BinaryIO, length: int = 0
            ) -> None:
                count = self.fixture["fail_after"].get(Path(source.name).name)
                if count is None:
                    transfer(source, target, length)
                    return
                target.write(source.read(count))
                raise TransferError

            for flag in (
                "_HAS_FCOPYFILE",
                "_USE_CP_COPY_FILE_RANGE",
                "_USE_CP_SENDFILE",
                "_WINDOWS",
            ):
                patch.setattr(shutil, flag, False, raising=False)
            patch.setattr(shutil, "copyfileobj", transfer_with_error)

    def execute(self, monkeypatch: pytest.MonkeyPatch) -> str:
        archive = self.fixture["archive"]
        version = VERSION if archive["valid_version"] else "invalid"
        with monkeypatch.context() as patch:
            patch.setattr(
                sys,
                "argv",
                [
                    "release.py",
                    "--root",
                    str(self.root),
                    "package",
                    "--binary",
                    str(self.root / "hoimin"),
                    "--platform",
                    archive["platform"],
                    "--version",
                    version,
                    "--directory",
                    str(self.directory),
                ],
            )
            self.observe_calls(patch)
            self.inject_errors(patch)
            try:
                release.main()
            except (OSError, ValueError) as error:
                return self.classify(error)
        return "ok"

    def classify(self, error: OSError | ValueError) -> str:
        if not self.scanned:
            if isinstance(error, ArchiveCloseError):
                return "archive_failed"
            if isinstance(error, ValueError) and error.args == (
                "invalid release version: 'invalid'",
            ):
                return "archive_failed"
            if isinstance(error, FileNotFoundError) and error.filename == str(
                self.root / "LICENSE"
            ):
                return "archive_failed"
            raise error
        return self.classify_copy_error(error)

    def classify_copy_error(self, error: OSError | ValueError) -> str:
        name = self.attempted[-1]
        source = self.wheels / name
        if isinstance(error, TransferError):
            return f"transfer_error:{name}"
        if isinstance(error, FileNotFoundError) and error.filename == str(source):
            return f"missing_source:{name}"
        reported = error.__cause__ if isinstance(error, FileNotFoundError) else error
        if isinstance(reported, (IsADirectoryError, PermissionError)):
            if reported.filename == str(source) and source.is_dir():
                return f"source_directory:{name}"
            target = self.directory / name
            if reported.filename == str(target) and target.is_dir():
                return f"destination_directory:{name}"
        raise error

    def observe_archive(self) -> dict[str, object]:
        if not self.archive_path.exists():
            return {"kind": "absent"}
        if self.archive_path.is_dir():
            return {"kind": "directory"}
        data = self.archive_path.read_bytes()
        if data == PREVIOUS:
            return {"kind": "previous"}
        if self.archive_path.suffix == ".zip":
            with zipfile.ZipFile(self.archive_path) as archive:
                members = archive.namelist()
                assert tuple(members) == ("hoimin.exe", *INVENTORY[1:])[: len(members)]
                assert archive.testzip() is None
            return {"kind": "zip", "members": len(members), "sealed": True}
        raw = gzip.decompress(data)
        if not raw:
            return {"kind": "tar.gz", "members": 0, "sealed": False}
        with tarfile.open(self.archive_path) as archive:
            entries = archive.getmembers()
            assert tuple(entry.name for entry in entries) == INVENTORY[: len(entries)]
            last = entries[-1]
            end = last.offset_data + ((last.size + 511) // 512) * 512
        return {
            "kind": "tar.gz",
            "members": len(entries),
            "sealed": raw[end:].startswith(bytes(1024)),
        }

    def observe_outputs(self) -> dict[str, File]:
        names = set(self.fixture["prior_wheels"])
        names.update(
            path.name for path in self.directory.iterdir() if path != self.archive_path
        )
        return {name: observe_file(self.directory / name) for name in names}


@pytest.mark.parametrize("fixture", cases())
def test_release_cli_wheel_stage_matches_lean(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, fixture: Fixture
) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    replay = StageReplay(tmp_path, fixture)
    result = replay.execute(monkeypatch)
    if replay.scanned:
        assert replay.archive_at_scan == replay.archive_path.read_bytes()
    assert {
        "result": result,
        "scanned": replay.scanned,
        "archive": replay.observe_archive(),
        "attempted": replay.attempted,
        "wheel_outputs": replay.observe_outputs(),
    } == fixture["expected"]
