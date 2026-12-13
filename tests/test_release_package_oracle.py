from __future__ import annotations

import errno
import gzip
import hashlib
import json
import os
import subprocess
import sys
import tarfile
import zipfile
import zlib
from collections.abc import Callable, Generator
from contextlib import ExitStack, contextmanager, nullcontext
from dataclasses import dataclass, field
from os import readlink
from os.path import relpath
from pathlib import Path
from stat import S_ISREG
from struct import Struct
from typing import BinaryIO, Literal, NotRequired, TypedDict, cast
from unittest.mock import patch

import pytest
from archive_smoke import extract_binary
from sbom_fixtures import COMMIT, attach_sboms
from test_release import command
from test_release import release as run_release
from test_release_checksum_oracle import release_files

from tools import release, release_archive

ROOT = Path(__file__).resolve().parents[1]
PACKAGE_CORPUS = ROOT / "formal/HoiminOracle/corpus/release-package.jsonl"
MEMBERS = (
    "hoimin",
    "README.md",
    "LICENSE",
    "vendor/ruff_python_parser/LICENSE",
    "licenses/zstandard.txt",
)
PREVIOUS = b"previous package bytes"
VERSION = "1.2.3"
ZIP_LOCAL_HEADER = Struct("<4s2xH6xIIIHH")


class ReadFault(TypedDict):
    written: int
    bytes: int
    ending: NotRequired[Literal["premature_eof", "eof_probe_error"]]


class Growth(TypedDict):
    sampled: int
    extra: int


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
    read_faults: NotRequired[dict[str, ReadFault]]
    growing_inputs: NotRequired[dict[str, Growth]]


class Fixture(TypedDict):
    schema: int
    mode: str
    id: str
    attempt: Attempt
    expected: dict[str, object]
    retry_expected: dict[str, object] | None
    installation: dict[str, object]


class ArchiveOpenFixture(TypedDict):
    schema: int
    platform: str
    archive_open: str
    first: dict[str, object]
    retry: dict[str, object]


class PackageCloseError(OSError):
    """A reported failure after the archive library completed its close."""


class GzipCloseError(OSError):
    """A reported failure after closing the gzip stream."""


class MemberReadError(OSError):
    """A reported failure while an archive copies an input file."""


class InterruptedInput:
    def __init__(
        self, path: Path, source: BinaryIO, fault: ReadFault, observed: dict[Path, str]
    ) -> None:
        self.path = path
        self._read = source.read
        self.remaining = fault["written"]
        self.ending = fault.get("ending")
        self.observed = observed

    def read(self, size: int | None = -1, /) -> bytes:
        assert size is not None
        assert size > 0
        if not self.remaining:
            self.observed[self.path] = "io_error"
            msg = "injected input read failure"
            raise MemberReadError(errno.EIO, msg, str(self.path))
        if self.ending is None:
            assert size <= self.remaining
        payload = self._read(min(size, self.remaining))
        self.remaining -= len(payload)
        return payload


def package_rows() -> list[Fixture]:
    rows = map(json.loads, PACKAGE_CORPUS.read_text(encoding="utf-8").splitlines())
    return [cast("Fixture", row) for row in rows if "archive_open" not in row]


def archive_open_rows() -> list[object]:
    rows = map(json.loads, PACKAGE_CORPUS.read_text(encoding="utf-8").splitlines())
    return [pytest.param(row, id=row["id"]) for row in rows if "archive_open" in row]


@pytest.mark.parametrize("fixture", archive_open_rows())
def test_archive_file_access_matches_lean(
    tmp_path: Path, fixture: ArchiveOpenFixture
) -> None:
    assert fixture["schema"] == 1
    platform, event = fixture["platform"], fixture["archive_open"]
    if event != "occupied_candidate" and not hasattr(os, "mkfifo"):
        pytest.skip("named pipes require mkfifo")
    binary = tmp_path / "compiled"
    binary.write_bytes(b"new executable")
    peer = tmp_path / "unrelated"
    peer.write_bytes(b"unrelated file")
    directory = tmp_path / "dist"
    directory.mkdir()
    extension = "zip" if platform.startswith("windows") else "tar.gz"
    published = directory / f"hoimin-v{VERSION}-{platform}.{extension}"
    published.write_bytes(PREVIOUS)
    script = """\
import json
import os
import sys
import tarfile
import zipfile
from contextlib import contextmanager
from pathlib import Path
from unittest.mock import patch

from tools import release, release_archive

binary, published, peer = map(Path, sys.argv[1:4])
platform, version, event = sys.argv[4:]
approved_peer = peer.read_bytes()
previous = published.read_bytes()
original_binary = binary.read_bytes()
write_archive = release_archive.write_archive
verify_archive = release_archive.verify_archive
open_archive_file = release_archive.open_release_file
writing = False
changed_candidate = None

def replace_with_fifo(path):
    path.unlink()
    os.mkfifo(path)

def write_after_change(candidate, files, *, windows):
    global writing
    if event == "source_fifo":
        replace_with_fifo(binary)
    elif event == "occupied_candidate":
        os.link(peer, candidate)
    writing = True
    try:
        write_archive(candidate, files, windows=windows)
    finally:
        writing = False

def verify_after_change(candidate, expected, *, windows):
    global changed_candidate
    if event == "readback_fifo":
        replace_with_fifo(candidate)
        changed_candidate = candidate
    verify_archive(candidate, expected, windows=windows)

@contextmanager
def open_then_replace(path):
    with open_archive_file(path) as stream:
        if event == "source_fifo_after_open" and writing and path == binary:
            replace_with_fifo(path)
        yield stream

def observe(result, expected_binary):
    assert list(published.parent.iterdir()) == [published]
    is_previous = published.read_bytes() == previous
    if not is_previous:
        if published.suffix == ".zip":
            with zipfile.ZipFile(published) as archive:
                contents = archive.read("hoimin.exe")
        else:
            with tarfile.open(published, "r:gz") as archive:
                stream = archive.extractfile("hoimin")
                assert stream is not None
                with stream:
                    contents = stream.read()
        assert contents == expected_binary
    print(json.dumps({
        "result": result,
        "published": "previous" if is_previous else "archive",
        "peer_changed": peer.read_bytes() != approved_peer,
    }))

with (
    patch.object(release_archive, "write_archive", write_after_change),
    patch.object(release_archive, "verify_archive", verify_after_change),
    patch.object(release_archive, "open_release_file", open_then_replace),
):
    try:
        release.package(Path.cwd(), binary, platform, version, published.parent)
    except FileExistsError:
        observe("occupied_candidate", original_binary)
    except release.NonRegularReleaseFileError as error:
        if str(error).endswith(str(binary)):
            observe("source_nonregular", original_binary)
        else:
            assert changed_candidate is not None
            assert str(error).endswith(str(changed_candidate))
            observe("draft_nonregular", original_binary)
    else:
        observe("packaged", original_binary)

if event.startswith("source_fifo"):
    assert binary.is_fifo()
    binary.unlink()
retry_binary = b"rebuilt executable"
binary.write_bytes(retry_binary)
release.package(Path.cwd(), binary, platform, version, published.parent)
observe("packaged", retry_binary)
"""
    completed = subprocess.run(  # noqa: S603 -- Fixed script and fixture paths.
        [
            sys.executable,
            "-c",
            script,
            str(binary),
            str(published),
            str(peer),
            platform,
            VERSION,
            event,
        ],
        cwd=ROOT,
        capture_output=True,
        text=True,
        check=False,
        timeout=4,
    )
    assert completed.returncode == 0, completed.stderr
    assert list(map(json.loads, completed.stdout.splitlines())) == [
        fixture["first"],
        fixture["retry"],
    ]


@pytest.mark.parametrize("cut", ["before-replace", "after-replace"])
def test_archive_retry_restores_inventory_after_process_exit(
    tmp_path: Path, cut: str
) -> None:
    directory = tmp_path / "assets"
    files = release_files(directory)
    binary = tmp_path / "hoimin"
    binary.write_bytes(b"new executable")
    archive = directory / f"hoimin-v{VERSION}-linux-x86_64.tar.gz"
    previous = archive.read_bytes()
    crashed = command(
        sys.executable,
        "-c",
        """\
import os
import sys
from pathlib import Path
from unittest.mock import patch

from tools import release

root, binary, version, directory, cut = sys.argv[1:]
replace = Path.replace

def replace_or_exit(candidate, destination):
    if cut == "after-replace":
        replace(candidate, destination)
    os._exit(74)

with patch.object(Path, "replace", autospec=True, side_effect=replace_or_exit):
    release.package(Path(root), Path(binary), "linux-x86_64", version, Path(directory))
""",
        str(ROOT),
        str(binary),
        VERSION,
        str(directory),
        cut,
        cwd=ROOT,
    )

    assert crashed.returncode == 74, crashed.stderr
    if cut == "before-replace":
        assert archive.read_bytes() == previous
    else:
        with tarfile.open(archive, "r:gz") as published:
            executable = published.extractfile("hoimin")
            assert executable is not None
            assert executable.read() == binary.read_bytes()

    release.package(ROOT, binary, "linux-x86_64", VERSION, directory)
    attach_sboms([path for path in files if not path.name.endswith(".cdx.json")])
    manifest = release.checksums(directory, VERSION, COMMIT)

    assert (directory / "SHA256SUMS").read_bytes() == manifest
    assert set(directory.iterdir()) == {*files, directory / "SHA256SUMS"}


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


def inject_close_failure(mocks: ExitStack) -> None:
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

    mocks.enter_context(
        patch.object(
            zipfile.ZipFile, "close", autospec=True, side_effect=close_zip_with_error
        )
    )
    mocks.enter_context(
        patch.object(
            tarfile.TarFile, "close", autospec=True, side_effect=close_tar_with_error
        )
    )


def inject_gzip_close_failure(mocks: ExitStack) -> None:
    close_gzip = gzip.GzipFile.close

    def close_gzip_with_error(archive: gzip.GzipFile) -> None:
        open_before = not archive.closed
        close_gzip(archive)
        if open_before:
            msg = "gzip close reported a late failure"
            raise GzipCloseError(msg)

    mocks.enter_context(
        patch.object(
            gzip.GzipFile, "close", autospec=True, side_effect=close_gzip_with_error
        )
    )


@dataclass
class PackageReplay:
    root: Path
    attempt: Attempt
    directory: Path = field(init=False)
    output: Path = field(init=False)
    sources: dict[str, Path] = field(init=False)
    read_endings: dict[Path, str] = field(default_factory=dict, init=False)
    before_growth: dict[Path, bytes] = field(default_factory=dict, init=False)
    opened_payloads: dict[Path, bytes] = field(default_factory=dict, init=False)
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

    def instrument(self, mocks: ExitStack) -> None:
        mkdir = Path.mkdir
        faults = self.attempt.get("read_faults", {})
        growing = self.attempt.get("growing_inputs", {})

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
                for role, fault in faults.items():
                    size = fault["bytes"]
                    assert 0 <= fault["written"] <= size
                    assert (fault["written"] == size) == (
                        fault.get("ending") == "eof_probe_error"
                    )
                    self.prepare_sized_input(role, size)
                for role, growth in growing.items():
                    self.prepare_sized_input(role, growth["sampled"])

        mocks.enter_context(
            patch.object(Path, "mkdir", autospec=True, side_effect=mkdir_after_probe)
        )
        if not self.attempt["close_ok"]:
            inject_close_failure(mocks)
        if not self.attempt["gzip_close_ok"]:
            inject_gzip_close_failure(mocks)
        if faults or growing:
            self.instrument_reads(mocks, faults, growing)

    def prepare_sized_input(self, role: str, size: int) -> None:
        assert self.attempt["inputs"][role] == ("file" if size else "empty")
        pattern = role.encode()
        self.sources[role].write_bytes((pattern * (size // len(pattern) + 1))[:size])

    def instrument_reads(
        self,
        mocks: ExitStack,
        faults: dict[str, ReadFault],
        growing: dict[str, Growth],
    ) -> None:
        faults_by_path = {self.sources[role]: fault for role, fault in faults.items()}
        growth_by_path = {
            self.sources[role]: growth for role, growth in growing.items()
        }
        sampled_sizes = {
            path: growth["sampled"] for path, growth in growth_by_path.items()
        }
        sampled_sizes.update(
            (path, fault["bytes"])
            for path, fault in faults_by_path.items()
            if fault.get("ending") == "premature_eof"
        )
        member_paths = set(self.sources.values())
        open_file = release_archive.open_release_file

        @contextmanager
        def open_for_archive(path: Path) -> Generator[BinaryIO]:
            with open_file(path) as source:
                if growing and path in member_paths:
                    self.opened_payloads[path] = path.read_bytes()
                fault = faults_by_path.get(path)
                reading = nullcontext()
                if fault is not None and fault.get("ending") != "premature_eof":
                    interrupt = InterruptedInput(path, source, fault, self.read_endings)
                    reading = patch.object(source, "read", interrupt.read)
                with reading:
                    yield source

        def after_metadata(path: Path) -> None:
            if (
                growth := growth_by_path.get(path)
            ) is not None and path not in self.before_growth:
                before = path.read_bytes()
                assert len(before) == growth["sampled"]
                self.check_earlier_aliases(path, before)
                self.before_growth[path] = before
                assert growth["extra"] > 0
                with path.open("ab") as stream:
                    stream.write(b"+" * growth["extra"])
                self.opened_payloads[path] = path.read_bytes()
            if (fault := faults_by_path.get(path)) is not None and fault.get(
                "ending"
            ) == "premature_eof":
                with path.open("r+b") as stream:
                    before = stream.read()
                    assert len(before) == fault["bytes"]
                    stream.truncate(fault["written"])
                self.opened_payloads[path] = before
                self.read_endings[path] = "premature_eof"

        mocks.enter_context(
            patch.object(release_archive, "open_release_file", open_for_archive)
        )
        if sampled_sizes:
            self.observe_size_samples(mocks, sampled_sizes, after_metadata)

    def check_earlier_aliases(self, path: Path, before: bytes) -> None:
        for earlier in self.sources.values():
            if earlier == path:
                break
            if earlier.is_file() and earlier.samefile(path):
                assert self.opened_payloads[earlier] == before

    def observe_size_samples(
        self,
        mocks: ExitStack,
        sizes: dict[Path, int],
        after_metadata: Callable[[Path], None],
    ) -> None:
        zip_file_info = release_archive.zip_file_info
        tar_gettarinfo = tarfile.TarFile.gettarinfo

        def zip_sample(name: str, source: BinaryIO) -> zipfile.ZipInfo:
            info = zip_file_info(name, source)
            path = Path(source.name)
            if path in sizes:
                assert info.file_size == sizes[path]
                after_metadata(path)
            return info

        def tar_sample(
            archive: tarfile.TarFile,
            name: Path,
            arcname: str,
            fileobj: BinaryIO | None = None,
        ) -> tarfile.TarInfo | None:
            info = tar_gettarinfo(archive, name, arcname, fileobj)
            if name in sizes:
                assert info is not None
                assert info.size == (0 if info.islnk() else sizes[name])
                after_metadata(name)
            return info

        if self.format == "zip":
            mocks.enter_context(
                patch.object(release_archive, "zip_file_info", side_effect=zip_sample)
            )
        else:
            mocks.enter_context(
                patch.object(
                    tarfile.TarFile, "gettarinfo", autospec=True, side_effect=tar_sample
                )
            )

    def opened_payload(self, path: Path) -> bytes:
        return (
            self.opened_payloads[path]
            if path in self.opened_payloads
            else path.read_bytes()
        )

    def package(self) -> None:
        release.package(
            self.root,
            self.sources["hoimin"],
            self.attempt["platform"],
            self.version,
            self.directory,
        )

    def write_unverified_archive(self) -> None:
        output, files = release.standalone_package_inputs(
            self.root,
            self.sources["hoimin"],
            self.attempt["platform"],
            self.version,
            self.directory,
        )
        with output.open("wb") as stream:
            release_archive.write_archive_to(
                stream, files, windows=self.format == "zip"
            )

    def classify_io_error(self, error: OSError) -> str:
        if isinstance(error, (PackageCloseError, GzipCloseError)):
            return (
                "gzip_close_failed"
                if isinstance(error, GzipCloseError)
                else "close_failed"
            )
        if error.args == ("unexpected end of data",) and self.format == "tar.gz":
            (role,) = (
                role
                for role, path in self.sources.items()
                if self.read_endings.get(path) == "premature_eof"
            )
            return f"unexpected_eof:{role}"
        if error.filename is not None:
            return self.classify_path_error(Path(error.filename), error)
        raise error

    def classify_path_error(self, path: Path, error: OSError) -> str:
        if path == self.directory:
            return "mkdir_failed"
        if path == self.output:
            return "open_failed"
        roles = {path: role for role, path in self.sources.items()}
        if path in roles:
            if isinstance(error, MemberReadError):
                return f"read_failed:{roles[path]}"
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

    def execute(self) -> str:
        with ExitStack() as mocks:
            self.instrument(mocks)
            try:
                self.write_unverified_archive()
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

    def zip_contents(self) -> tuple[list[dict[str, object]], dict[str, object] | None]:
        entries: list[dict[str, object]] = []
        with zipfile.ZipFile(self.output) as archive:
            members = archive.infolist()
            for index, info in enumerate(members):
                name = info.filename.removesuffix("/")
                role = "hoimin" if name == "hoimin.exe" else name
                source = self.sources[role]
                assert ((info.external_attr >> 16) & 0o777) == (
                    source.stat().st_mode & 0o777
                )
                entry: dict[str, object] = {
                    "name": info.filename,
                    "forced_executable_mode": False,
                }
                if info.is_dir():
                    entry["kind"] = "directory"
                else:
                    data = archive.read(info)
                    expected = self.opened_payload(source)
                    ending = self.read_endings.get(source)
                    if ending == "io_error":
                        assert index == len(members) - 1
                        assert data == expected[: len(data)]
                        self.check_zip_payload(info, data)
                        return entries, interrupted_entry(
                            info.filename, len(data), info.file_size
                        )
                    if len(data) < len(expected):
                        assert ending == "premature_eof"
                        assert data == expected[: len(data)]
                        self.check_zip_payload(info, data)
                        entry.update(kind="short_file", written=info.file_size)
                    else:
                        assert data == expected
                        entry["kind"] = "file" if data else "empty"
                        if source in self.opened_payloads:
                            assert S_ISREG(info.external_attr >> 16)
                            self.check_zip_payload(info, data)
                        if source in self.before_growth:
                            entry.update(kind="grown_file", written=info.file_size)
                entries.append(entry)
        return entries, None

    def check_zip_payload(self, info: zipfile.ZipInfo, data: bytes) -> None:
        with self.output.open("rb") as stream:
            stream.seek(info.header_offset)
            header = stream.read(ZIP_LOCAL_HEADER.size)
            signature, flags, crc, compressed, size, name_size, extra_size = (
                ZIP_LOCAL_HEADER.unpack(header)
            )
            assert signature == b"PK\x03\x04"
            assert flags == info.flag_bits
            assert (
                flags & 0x08 == 0
            )  # Seekable output stores sizes in the local header.
            assert (crc, compressed, size) == (
                info.CRC,
                info.compress_size,
                info.file_size,
            )
            stream.seek(name_size + extra_size, 1)
            payload = stream.read(compressed)
        assert info.compress_type == zipfile.ZIP_DEFLATED
        inflater = zlib.decompressobj(-zlib.MAX_WBITS)
        assert inflater.decompress(payload) == data
        assert inflater.eof
        assert not inflater.unused_data

    def contents(
        self,
    ) -> tuple[list[dict[str, object]], bool, dict[str, object] | None]:
        if self.format == "zip":
            entries, interrupted = self.zip_contents()
            return entries, True, interrupted

        uncompressed = gzip.decompress(self.output.read_bytes())
        if not uncompressed:
            return [], False, None
        entries = []
        end = 0
        with tarfile.open(self.output) as archive:
            for info in archive:
                available = len(uncompressed) - info.offset_data
                if info.isfile() and available < info.size:
                    source = self.sources[info.name]
                    expected = self.opened_payload(source)
                    assert info.size == len(expected)
                    assert uncompressed[info.offset_data :] == expected[:available]
                    assert info.mode == tar_mode(info, source)
                    with pytest.raises(
                        tarfile.ReadError, match="unexpected end of data"
                    ):
                        archive.next()
                    return (
                        entries,
                        False,
                        interrupted_entry(info.name, available, info.size),
                    )
                entries.append(self.tar_entry(info, archive))
                data_end = info.offset_data + info.size
                end = info.offset_data + ((info.size + 511) // 512) * 512
                assert uncompressed[data_end:end] == bytes(end - data_end)
        return entries, uncompressed[end:].startswith(bytes(1024)), None

    def tar_entry(
        self, info: tarfile.TarInfo, archive: tarfile.TarFile
    ) -> dict[str, object]:
        source = self.sources[info.name]
        executable = info.name == "hoimin"
        assert info.mode == tar_mode(info, source)
        entry: dict[str, object] = {
            "name": info.name,
            "forced_executable_mode": executable,
        }
        if info.issym():
            assert info.linkname == readlink(source)  # noqa: PTH115 - TAR keeps the raw target
            entry["kind"] = "link"
            return entry

        data_source = source
        if info.islnk():
            assert info.size == 0
            anchor = archive.getmember(info.linkname)
            assert anchor.isfile()
            assert anchor.offset < info.offset
            data_source = self.sources[info.linkname]
            assert source.samefile(data_source)
        else:
            assert info.isfile()
        stream = archive.extractfile(info)
        assert stream is not None
        with stream:
            contents = stream.read()
        expected = self.before_growth.get(data_source)
        if expected is None:
            expected = self.opened_payload(data_source)
        assert contents == expected
        if info.islnk():
            entry.update(kind="hardlink", target=info.linkname)
        elif source in self.before_growth:
            entry.update(kind="grown_file", written=info.size)
        else:
            entry["kind"] = "file" if contents else "empty"
        return entry

    def observe_output(self) -> dict[str, object]:
        if not self.output.exists():
            return {"kind": "absent"}
        if self.output.is_dir():
            return {"kind": "directory"}
        if self.output.read_bytes() == PREVIOUS:
            return {"kind": "previous"}
        entries, sealed, interrupted = self.contents()
        output = {
            "kind": "archive",
            "format": self.format,
            "sealed": sealed,
            "entries": entries,
        }
        if interrupted is not None:
            output["interrupted"] = interrupted
        return output


def interrupted_entry(name: str, written: int, declared_size: int) -> dict[str, object]:
    return {"name": name, "written": written, "declared_size": declared_size}


def tar_mode(info: tarfile.TarInfo, source: Path) -> int:
    return 0o755 if info.name == "hoimin" else source.lstat().st_mode & 0o777


@pytest.mark.parametrize(
    "fixture", [pytest.param(row, id=row["id"]) for row in package_rows()]
)
def test_unverified_archive_writer_matches_lean(
    tmp_path: Path, fixture: Fixture
) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    replay = PackageReplay(tmp_path, fixture["attempt"])
    result = replay.execute()
    assert replay.before_growth.keys() == {
        replay.sources[role] for role in fixture["attempt"].get("growing_inputs", {})
    }
    assert {"result": result, "output": replay.observe_output()} == fixture["expected"]
    for role, fault in fixture["attempt"].get("read_faults", {}).items():
        if fault.get("ending") == "premature_eof":
            source = replay.sources[role]
            assert replay.read_endings[source] == "premature_eof"
            assert source.stat().st_size == fault["written"]
    if fixture["retry_expected"] is not None:
        replay.read_endings.clear()
        replay.before_growth.clear()
        replay.opened_payloads.clear()
        for name in MEMBERS:
            prepare_source(
                replay.sources[name], "file", root=tmp_path, payload=name.encode()
            )
        replay.package()
        assert {"result": "packaged", "output": replay.observe_output()} == fixture[
            "retry_expected"
        ]


@pytest.mark.parametrize(
    "fixture",
    [
        pytest.param(row, id=row["id"])
        for row in package_rows()
        if row["attempt"]["platform"].startswith("windows")
        and row["expected"]["result"] == "packaged"
        and any(
            role != "hoimin" and fault.get("ending") == "premature_eof"
            for role, fault in row["attempt"].get("read_faults", {}).items()
        )
    ],
)
def test_checksum_gate_binds_unverified_zip_with_a_short_notice(
    tmp_path: Path, fixture: Fixture
) -> None:
    replay = PackageReplay(tmp_path, fixture["attempt"])
    assert replay.execute() == "packaged"
    assert replay.observe_output() == fixture["expected"]["output"]

    directory = tmp_path / "release-assets"
    release_files(directory, standalone=replay.output)
    archive = directory / replay.output.name
    args = (
        "checksums",
        "--directory",
        str(directory),
        "--version",
        VERSION,
        "--commit",
        COMMIT,
    )
    for flags in ((), ("--verify",)):
        result = run_release(tmp_path, *args, *flags)
        assert result.returncode == 0, result.stderr

    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    manifest = (directory / "SHA256SUMS").read_text(encoding="utf-8")
    assert f"{digest}  {archive.name}" in manifest.splitlines()

    binary = extract_binary(archive, tmp_path / "unpacked", "hoimin.exe")
    assert binary.read_bytes() == replay.sources["hoimin"].read_bytes()


@pytest.mark.parametrize(
    "fixture",
    [
        pytest.param(row, id=row["id"])
        for row in package_rows()
        if row["id"]
        in {
            "zip_early_eof_keeps_short_chunk_and_finishes_archive",
            "zip_early_eof_before_first_byte_finishes_with_empty_entry",
            "zip_reads_appended_bytes_beyond_sampled_size",
            "zip_reads_growth_from_sampled_empty_file",
            "zip_close_error_after_complete_archive",
            "tar_close_error_after_complete_archive",
            "tar_gzip_close_error_after_complete_archive",
        }
    ],
)
def test_archive_candidate_failure_preserves_the_previous_archive(
    tmp_path: Path, fixture: Fixture
) -> None:
    replay = PackageReplay(tmp_path, fixture["attempt"])
    replay.package()
    previous = replay.output.read_bytes()

    replay.sources["hoimin"].write_bytes(b"rebuilt executable")
    faults = fixture["attempt"].get("read_faults", {})
    growing = fixture["attempt"].get("growing_inputs", {})
    for role, fault in faults.items():
        replay.prepare_sized_input(role, fault["bytes"])
    for role, growth in growing.items():
        replay.prepare_sized_input(role, growth["sampled"])
    sources = {role: path.read_bytes() for role, path in replay.sources.items()}

    write_archive = release_archive.write_archive

    def write_with_fault(
        output: Path, files: dict[str, Path], *, windows: bool
    ) -> None:
        with ExitStack() as mocks:
            if not fixture["attempt"]["close_ok"]:
                inject_close_failure(mocks)
            if not fixture["attempt"]["gzip_close_ok"]:
                inject_gzip_close_failure(mocks)
            if faults or growing:
                replay.instrument_reads(mocks, faults, growing)
            write_archive(output, files, windows=windows)

    errors = {
        "close_failed": (PackageCloseError, "archive close reported a late failure"),
        "gzip_close_failed": (GzipCloseError, "gzip close reported a late failure"),
        "candidate_mismatch": (ValueError, "standalone archive member content changed"),
    }
    result = fixture["installation"]["result"]
    assert isinstance(result, str)
    error, message = errors[result]
    with (
        patch.object(
            release_archive,
            "write_archive",
            autospec=True,
            side_effect=write_with_fault,
        ),
        pytest.raises(error, match=message),
    ):
        replay.package()

    assert fixture["installation"]["output"] == {"kind": "previous"}
    assert replay.output.read_bytes() == previous
    assert list(replay.directory.iterdir()) == [replay.output]

    for role, source in replay.sources.items():
        source.write_bytes(sources[role])
    replay.package()

    assert list(replay.directory.iterdir()) == [replay.output]
    assert_archive_payloads(replay, sources)


def assert_archive_payloads(replay: PackageReplay, sources: dict[str, bytes]) -> None:
    if replay.format == "zip":
        with zipfile.ZipFile(replay.output) as archive:
            assert archive.namelist() == ["hoimin.exe", *MEMBERS[1:]]
            assert archive.read("hoimin.exe") == sources["hoimin"]
            for role in MEMBERS[1:]:
                assert archive.read(role) == sources[role]
    else:
        with tarfile.open(replay.output) as tar_archive:
            assert tar_archive.getnames() == list(MEMBERS)
            for role in MEMBERS:
                stream = tar_archive.extractfile(role)
                assert stream is not None
                with stream:
                    assert stream.read() == sources[role]


@pytest.mark.parametrize(
    "fixture_id", ["windows_normal_inventory", "linux_normal_inventory"]
)
def test_archive_rejects_a_same_size_notice_edit(
    tmp_path: Path, fixture_id: str
) -> None:
    fixture = next(row for row in package_rows() if row["id"] == fixture_id)
    replay = PackageReplay(tmp_path, fixture["attempt"])
    replay.package()
    previous = replay.output.read_bytes()
    notice = replay.sources["LICENSE"]
    original = notice.read_bytes()
    updated = original[::-1]
    assert original != updated
    write = release_archive.write_archive

    def write_after_edit(
        output: Path, files: dict[str, Path], *, windows: bool
    ) -> None:
        assert notice.read_bytes() == original
        notice.write_bytes(updated)
        write(output, files, windows=windows)

    with (
        patch.object(
            release_archive,
            "write_archive",
            autospec=True,
            side_effect=write_after_edit,
        ),
        pytest.raises(
            ValueError, match="standalone archive member content changed: LICENSE"
        ),
    ):
        replay.package()

    assert notice.read_bytes() == updated
    assert list(replay.directory.iterdir()) == [replay.output]
    assert replay.output.read_bytes() == previous
    replay.package()

    assert_archive_payloads(
        replay, {role: path.read_bytes() for role, path in replay.sources.items()}
    )


def test_failed_archive_replacement_preserves_verified_destination(
    tmp_path: Path,
) -> None:
    fixture = next(
        row for row in package_rows() if row["id"] == "windows_normal_inventory"
    )
    replay = PackageReplay(tmp_path, fixture["attempt"])
    replay.package()
    previous = replay.output.read_bytes()
    replay.sources["hoimin"].write_bytes(b"replacement executable")
    replace = Path.replace

    def refuse_archive(source: Path, target: Path) -> Path:
        if target == replay.output:
            assert source.parent.parent == target.parent
            with zipfile.ZipFile(source) as candidate:
                assert candidate.read("hoimin.exe") == b"replacement executable"
            msg = "archive replacement refused"
            raise PermissionError(msg)
        return replace(source, target)

    with (
        patch.object(Path, "replace", autospec=True, side_effect=refuse_archive),
        pytest.raises(PermissionError, match="archive replacement refused"),
    ):
        replay.package()

    assert replay.output.read_bytes() == previous
    assert list(replay.directory.iterdir()) == [replay.output]
    replay.package()
    assert_archive_payloads(
        replay, {role: path.read_bytes() for role, path in replay.sources.items()}
    )
