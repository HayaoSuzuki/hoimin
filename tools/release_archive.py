"""Stage standalone archives and verify their uncompressed payloads."""

from __future__ import annotations

import gzip
import hashlib
import os
import shutil
import tarfile
import time
import zipfile
from pathlib import Path
from typing import TYPE_CHECKING, Protocol

if TYPE_CHECKING or bool(__package__):
    from .release_file import open_release_file
    from .release_staging import artifact_directory_lock, owned_stage
else:
    from release_file import open_release_file
    from release_staging import artifact_directory_lock, owned_stage

if TYPE_CHECKING:
    from collections.abc import Sequence
    from typing import BinaryIO

CHUNK_SIZE = 1024 * 1024
ZIP_COPY_CHUNK = 8 * 1024
EXECUTABLE_MODE = 0o755
type Fingerprint = tuple[int, bytes]


class Readable(Protocol):
    def read(self, size: int, /) -> bytes: ...


def fingerprint(stream: Readable) -> Fingerprint:
    digest = hashlib.sha256()
    size = 0
    while chunk := stream.read(CHUNK_SIZE):
        size += len(chunk)
        digest.update(chunk)
    return size, digest.digest()


def fingerprint_file(path: Path) -> Fingerprint:
    with open_release_file(path) as stream:
        return fingerprint(stream)


def zip_file_info(name: str, source: BinaryIO) -> zipfile.ZipInfo:
    metadata = os.fstat(source.fileno())
    modified = time.localtime(metadata.st_mtime)
    info = zipfile.ZipInfo(
        name,
        (
            modified.tm_year,
            modified.tm_mon,
            modified.tm_mday,
            modified.tm_hour,
            modified.tm_min,
            modified.tm_sec,
        ),
    )
    info.external_attr = (metadata.st_mode & 0xFFFF) << 16
    info.file_size = metadata.st_size
    info.compress_type = zipfile.ZIP_DEFLATED
    return info


def write_archive_to(
    output: BinaryIO, files: dict[str, Path], *, windows: bool
) -> None:
    if windows:
        with zipfile.ZipFile(output, "w", zipfile.ZIP_DEFLATED) as archive:
            for name, path in files.items():
                if path.is_dir():
                    info = zipfile.ZipInfo.from_file(path, name)
                    if info.is_dir():
                        info.compress_size = info.CRC = 0
                        archive.mkdir(info)
                        continue
                with open_release_file(path) as source:
                    info = zip_file_info(name, source)
                    with archive.open(info, "w") as member:
                        shutil.copyfileobj(source, member, ZIP_COPY_CHUNK)
    else:
        with tarfile.open(fileobj=output, mode="w:gz") as archive:
            for name, path in files.items():
                symbolic_link = path.is_symlink()
                with open_release_file(path) as source:
                    # Preserve explicit TAR link metadata for symbolic links.
                    metadata_source = None if symbolic_link else source
                    info = archive.gettarinfo(
                        path, arcname=name, fileobj=metadata_source
                    )
                    if info is None or (symbolic_link and not info.issym()):
                        msg = f"unsupported standalone TAR member: {name}"
                        raise ValueError(msg)
                    if name == "hoimin":
                        info.mode = EXECUTABLE_MODE
                    archive.addfile(info, source)


def write_archive(output: Path, files: dict[str, Path], *, windows: bool) -> None:
    with output.open("xb") as draft:
        write_archive_to(draft, files, windows=windows)


def verify_names(actual: Sequence[str], expected: dict[str, Fingerprint]) -> None:
    if list(actual) != list(expected):
        msg = "standalone archive member names changed during packaging"
        raise ValueError(msg)


def verify_member(name: str, stream: Readable, expected: Fingerprint) -> None:
    if fingerprint(stream) != expected:
        msg = f"standalone archive member content changed: {name}"
        raise ValueError(msg)


def verify_archive(
    candidate: Path, expected: dict[str, Fingerprint], *, windows: bool
) -> None:
    with open_release_file(candidate) as stream:
        if windows:
            with zipfile.ZipFile(stream) as archive:
                verify_names(archive.namelist(), expected)
                for info in archive.infolist():
                    with archive.open(info) as member:
                        verify_member(info.filename, member, expected[info.filename])
        else:
            verify_tar_archive(stream, expected)


def verify_tar_archive(stream: BinaryIO, expected: dict[str, Fingerprint]) -> None:
    with (
        gzip.GzipFile(fileobj=stream, mode="rb") as compressed,
        tarfile.open(fileobj=compressed, mode="r:") as archive,
    ):
        members = archive.getmembers()
        verify_names([info.name for info in members], expected)
        for info in members:
            if info.name == "hoimin" and (
                not info.isfile() or info.mode != EXECUTABLE_MODE
            ):
                msg = "standalone TAR executable is not a regular executable file"
                raise ValueError(msg)
            member = archive.extractfile(info)
            if member is None:
                msg = f"standalone archive member has no file contents: {info.name}"
                raise ValueError(msg)
            with member:
                verify_member(info.name, member, expected[info.name])
        # Reading to EOF also validates the gzip trailer.
        while compressed.read(CHUNK_SIZE):
            pass


def install_archive(output: Path, files: dict[str, Path], *, windows: bool) -> None:
    expected = {name: fingerprint_file(source) for name, source in files.items()}
    if expected["hoimin.exe" if windows else "hoimin"][0] == 0:
        msg = "empty executable"
        raise ValueError(msg)
    name_digest = hashlib.sha256(output.name.encode("utf-8")).hexdigest()
    with (
        artifact_directory_lock(output.parent, purpose="archive"),
        owned_stage(
            output.parent / f".release-archive-{name_digest}",
            ".hoimin-release-archive",
            (output.name,),
            purpose="archive",
        ) as stage,
    ):
        candidate = stage / output.name
        write_archive(candidate, files, windows=windows)
        verify_archive(candidate, expected, windows=windows)
        candidate.replace(output)
