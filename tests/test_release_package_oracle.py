from __future__ import annotations

import gzip
import json
import sys
import tarfile
import zipfile
from dataclasses import dataclass, field
from os import readlink
from os.path import relpath
from pathlib import Path
from typing import NotRequired, TypedDict

import pytest

from tools import release

ROOT = Path(__file__).resolve().parents[1]
MEMBERS = (
    "hoimin",
    "README.md",
    "LICENSE",
    "vendor/ruff_python_parser/LICENSE",
    "licenses/zstandard.txt",
)
PREVIOUS = b"previous package bytes"
VERSION = "1.2.3"


class Attempt(TypedDict):
    version_ok: bool
    platform: str
    binary_probe: str
    mkdir_ok: bool
    initial_output: dict[str, str]
    inputs: dict[str, str]
    close_ok: bool
    gzip_close_ok: bool
    hardlinks: NotRequired[dict[str, str]]


class Fixture(TypedDict):
    schema: int
    mode: str
    id: str
    attempt: Attempt
    expected: dict[str, object]
    retry_expected: dict[str, object] | None


class PackageCloseError(OSError):
    """A reported failure after the archive library completed its close."""


class GzipCloseError(OSError):
    """A reported failure after closing the gzip stream."""


def cases() -> list[object]:
    path = ROOT / "formal/HoiminOracle/corpus/release-package.jsonl"
    rows = [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()]
    return [pytest.param(row, id=row["id"]) for row in rows]


def prepare_source(path: Path, kind: str, *, root: Path, payload: bytes) -> None:
    if kind == "missing":
        path.unlink(missing_ok=True)
    elif kind == "link":
        target = root / ("LICENSE" if path.name == "README.md" else "README.md")
        try:
            path.symlink_to(relpath(target, start=path.parent))
        except OSError as error:
            if sys.platform == "win32" and getattr(error, "winerror", None) == 1314:
                pytest.skip("Windows test process lacks symbolic link privilege")
            raise
    elif kind == "directory":
        path.mkdir()
    elif kind == "empty":
        path.write_bytes(b"")
    else:
        assert kind == "file"
        path.write_bytes(payload)


def close_error() -> PackageCloseError:
    return PackageCloseError("archive close reported a late failure")


def inject_close_failure(patch: pytest.MonkeyPatch) -> None:
    close_zip = zipfile.ZipFile.close
    close_tar = tarfile.TarFile.close

    def close_zip_with_error(archive: zipfile.ZipFile) -> None:
        open_before = archive.fp is not None
        close_zip(archive)
        if open_before:
            raise close_error()

    def close_tar_with_error(archive: tarfile.TarFile) -> None:
        close_tar(archive)
        raise close_error()

    patch.setattr(zipfile.ZipFile, "close", close_zip_with_error)
    patch.setattr(tarfile.TarFile, "close", close_tar_with_error)


def inject_gzip_close_failure(patch: pytest.MonkeyPatch) -> None:
    close_gzip = gzip.GzipFile.close

    def close_gzip_with_error(archive: gzip.GzipFile) -> None:
        open_before = not archive.closed
        close_gzip(archive)
        if open_before:
            msg = "gzip close reported a late failure"
            raise GzipCloseError(msg)

    patch.setattr(gzip.GzipFile, "close", close_gzip_with_error)


@dataclass
class PackageReplay:
    root: Path
    attempt: Attempt
    directory: Path = field(init=False)
    output: Path = field(init=False)
    sources: dict[str, Path] = field(init=False)
    passed_probe: bool = False

    def __post_init__(self) -> None:
        self.directory = self.root / "dist"
        self.sources = {name: self.root / name for name in MEMBERS}
        self.sources["hoimin"] = self.root / "compiled-executable"
        self.output = (
            self.directory
            / f"hoimin-v{self.version}-{self.attempt['platform']}.{self.format}"
        )
        for name in MEMBERS[1:]:
            source = self.sources[name]
            source.parent.mkdir(parents=True, exist_ok=True)
            prepare_source(
                source,
                self.attempt["inputs"][name],
                root=self.root,
                payload=name.encode(),
            )
        initial_binary = {"present": "file", "empty": "empty", "missing": "missing"}[
            self.attempt["binary_probe"]
        ]
        self.prepare_binary(initial_binary)
        self.materialize_hardlinks()
        if not self.attempt["mkdir_ok"]:
            self.directory.write_bytes(b"a file at the directory path")
        else:
            self.prepare_output()

    @property
    def format(self) -> str:
        return "zip" if self.attempt["platform"].startswith("windows") else "tar.gz"

    @property
    def version(self) -> str:
        return VERSION if self.attempt["version_ok"] else "invalid"

    def prepare_binary(self, kind: str) -> None:
        binary = self.sources["hoimin"]
        if kind in {"directory", "link"}:
            binary.unlink(missing_ok=True)
        prepare_source(binary, kind, root=self.root, payload=b"compiled executable")
        if binary.is_file() and not binary.is_symlink():
            binary.chmod(0o600)

    def prepare_output(self) -> None:
        previous = self.attempt["initial_output"]["kind"]
        if previous == "absent":
            return
        self.directory.mkdir()
        if previous == "directory":
            self.output.mkdir()
        else:
            assert previous == "previous"
            self.output.write_bytes(PREVIOUS)

    def materialize_hardlinks(self) -> None:
        for name, anchor in self.attempt.get("hardlinks", {}).items():
            kind = self.attempt["inputs"][name]
            assert kind in {"file", "empty"}
            assert self.attempt["inputs"][anchor] == kind
            path, source = self.sources[name], self.sources[anchor]
            path.unlink()
            path.hardlink_to(source)
            assert path.samefile(source)

    def instrument(self, patch: pytest.MonkeyPatch) -> None:
        mkdir = Path.mkdir

        def mkdir_after_probe(
            path: Path,
            mode: int = 0o777,
            *,
            parents: bool = False,
            exist_ok: bool = False,
        ) -> None:
            mkdir(path, mode=mode, parents=parents, exist_ok=exist_ok)
            if path == self.directory:
                self.passed_probe = True
                self.prepare_binary(self.attempt["inputs"]["hoimin"])

        patch.setattr(Path, "mkdir", mkdir_after_probe)
        if not self.attempt["close_ok"]:
            inject_close_failure(patch)
        if not self.attempt["gzip_close_ok"]:
            inject_gzip_close_failure(patch)

    def package(self) -> None:
        release.package(
            self.root,
            self.sources["hoimin"],
            self.attempt["platform"],
            self.version,
            self.directory,
        )

    def classify_io_error(self, error: OSError) -> str:
        if isinstance(error, PackageCloseError):
            return "close_failed"
        if isinstance(error, GzipCloseError):
            return "gzip_close_failed"
        if error.filename is not None:
            path = Path(error.filename)
            if path == self.directory:
                return "mkdir_failed"
            if path == self.output:
                return "open_failed"
            roles = {path: role for role, path in self.sources.items()}
            if path in roles:
                if path.is_dir() and isinstance(
                    error, (IsADirectoryError, PermissionError)
                ):
                    return f"directory_member:{roles[path]}"
                if isinstance(error, FileNotFoundError):
                    return self.missing_source(roles[path])
        raise error

    def missing_source(self, role: str) -> str:
        if role == "hoimin" and not self.passed_probe:
            return "missing_executable"
        return f"missing_member:{role}"

    def execute(self, monkeypatch: pytest.MonkeyPatch) -> str:
        with monkeypatch.context() as patch:
            self.instrument(patch)
            try:
                self.package()
            except OSError as error:
                return self.classify_io_error(error)
            except ValueError as error:
                if str(error) == "empty executable":
                    return "empty_executable"
                if str(error).startswith("unsupported platform:"):
                    return "unknown_platform"
                if "version" in str(error).lower():
                    return "invalid_version"
                raise
        return "packaged"

    def entries(self) -> tuple[list[dict[str, object]], bool]:
        if self.format == "zip":
            with zipfile.ZipFile(self.output) as archive:
                return [
                    zip_entry(info, archive, self.sources)
                    for info in archive.infolist()
                ], True

        uncompressed = gzip.decompress(self.output.read_bytes())
        if not uncompressed:
            return [], False
        with tarfile.open(self.output) as archive:
            members = archive.getmembers()
            entries = [tar_entry(info, archive, self.sources) for info in members]
        last_member = members[-1]
        end = last_member.offset_data + ((last_member.size + 511) // 512) * 512
        return entries, uncompressed[end:].startswith(bytes(1024))

    def observe_output(self) -> dict[str, object]:
        if not self.output.exists():
            return {"kind": "absent"}
        if self.output.is_dir():
            return {"kind": "directory"}
        if self.output.read_bytes() == PREVIOUS:
            return {"kind": "previous"}
        entries, sealed = self.entries()
        return {
            "kind": "archive",
            "format": self.format,
            "sealed": sealed,
            "entries": entries,
        }


def zip_entry(
    info: zipfile.ZipInfo, archive: zipfile.ZipFile, sources: dict[str, Path]
) -> dict[str, object]:
    name = info.filename.removesuffix("/")
    role = "hoimin" if name == "hoimin.exe" else name
    source = sources[role]
    assert ((info.external_attr >> 16) & 0o777) == (source.stat().st_mode & 0o777)
    if info.is_dir():
        kind = "directory"
    else:
        contents = archive.read(info)
        assert contents == source.read_bytes()
        kind = "file" if contents else "empty"
    return {"name": info.filename, "kind": kind, "forced_executable_mode": False}


def tar_entry(
    info: tarfile.TarInfo, archive: tarfile.TarFile, sources: dict[str, Path]
) -> dict[str, object]:
    source = sources[info.name]
    executable = info.name == "hoimin"
    expected_mode = 0o755 if executable else source.lstat().st_mode & 0o777
    assert info.mode == expected_mode
    if info.issym():
        assert info.linkname == readlink(source)  # noqa: PTH115 - TAR keeps the raw target
        kind = "link"
    else:
        assert info.isfile() or info.islnk()
        stream = archive.extractfile(info)
        assert stream is not None
        with stream:
            contents = stream.read()
        assert contents == source.read_bytes()
        kind = "hardlink" if info.islnk() else ("file" if contents else "empty")
    observed = {"name": info.name, "kind": kind, "forced_executable_mode": executable}
    if info.islnk():
        assert info.size == 0
        anchor = archive.getmember(info.linkname)
        assert anchor.isfile()
        assert anchor.offset < info.offset
        assert source.samefile(sources[info.linkname])
        observed["target"] = info.linkname
    return observed


@pytest.mark.parametrize("fixture", cases())
def test_release_package_matches_lean(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, fixture: Fixture
) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    replay = PackageReplay(tmp_path, fixture["attempt"])
    result = replay.execute(monkeypatch)
    assert {"result": result, "output": replay.observe_output()} == fixture["expected"]
    if fixture["retry_expected"] is not None:
        for name in MEMBERS:
            prepare_source(
                replay.sources[name], "file", root=tmp_path, payload=name.encode()
            )
        replay.package()
        assert {"result": "packaged", "output": replay.observe_output()} == fixture[
            "retry_expected"
        ]
