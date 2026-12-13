"""Open regular release inputs without waiting for named-pipe writers."""

from __future__ import annotations

import hashlib
import os
import shutil
import stat
from contextlib import contextmanager
from functools import partial
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from collections.abc import Generator
    from io import BufferedReader


class NonRegularReleaseFileError(ValueError):
    """The opened input does not identify a regular file."""


def _open_nonblocking(path: str, flags: int) -> int:
    return os.open(path, flags | getattr(os, "O_NONBLOCK", 0))


def _open_relative(directory_fd: int, path: str, flags: int) -> int:
    return os.open(
        Path(path).name,
        flags | getattr(os, "O_NONBLOCK", 0) | getattr(os, "O_NOFOLLOW", 0),
        dir_fd=directory_fd,
    )


@contextmanager
def open_release_file(
    path: Path,
    *,
    inspected: os.stat_result | None = None,
    directory_fd: int | None = None,
) -> Generator[BufferedReader]:
    opener = (
        _open_nonblocking
        if directory_fd is None
        else partial(_open_relative, directory_fd)
    )
    with open(path, "rb", opener=opener) as stream:
        opened = os.fstat(stream.fileno())
        if not stat.S_ISREG(opened.st_mode):
            msg = f"non-file release input: {path}"
            raise NonRegularReleaseFileError(msg)
        if inspected is not None and not os.path.samestat(inspected, opened):
            msg = f"release input changed before open: {path}"
            raise ValueError(msg)
        yield stream


def digest_release_file(path: Path, *, directory_fd: int | None = None) -> str:
    with open_release_file(path, directory_fd=directory_fd) as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def copy_release_file(source: Path, destination: Path) -> None:
    with open_release_file(source) as payload, destination.open("xb") as draft:
        shutil.copyfileobj(payload, draft)
