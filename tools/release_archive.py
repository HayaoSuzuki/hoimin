"""Stage standalone archives and verify their uncompressed payloads."""

from __future__ import annotations

import gzip
import hashlib
import tarfile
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

CHUNK_SIZE = 1024 * 1024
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


def write_archive(output: Path, files: dict[str, Path], *, windows: bool) -> None:
    if windows:
        with zipfile.ZipFile(output, "w", zipfile.ZIP_DEFLATED) as archive:
            for name, path in files.items():
                archive.write(path, name)
    else:
        with tarfile.open(output, "w:gz") as archive:
            for name, path in files.items():
                info = archive.gettarinfo(path, arcname=name)
                if name == "hoimin":
                    info.mode = EXECUTABLE_MODE
                with path.open("rb") as stream:
                    archive.addfile(info, stream)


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
    if windows:
        with zipfile.ZipFile(candidate) as archive:
            verify_names(archive.namelist(), expected)
            for info in archive.infolist():
                with archive.open(info) as member:
                    verify_member(info.filename, member, expected[info.filename])
    else:
        with (
            gzip.open(candidate, "rb") as compressed,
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
