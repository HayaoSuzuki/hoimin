"""Open regular release inputs without waiting for named-pipe writers."""

from __future__ import annotations

import hashlib
import os
import shutil
import stat
from contextlib import contextmanager
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from collections.abc import Generator
    from io import BufferedReader
    from pathlib import Path


class NonRegularReleaseFileError(ValueError):
    """The opened input does not identify a regular file."""


def _open_nonblocking(path: str, flags: int) -> int:
    return os.open(path, flags | getattr(os, "O_NONBLOCK", 0))


@contextmanager
def open_release_file(path: Path) -> Generator[BufferedReader]:
    with open(path, "rb", opener=_open_nonblocking) as stream:
        if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
            msg = f"non-file release input: {path}"
            raise NonRegularReleaseFileError(msg)
        yield stream


def digest_release_file(path: Path) -> str:
    with open_release_file(path) as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def copy_release_file(source: Path, destination: Path) -> None:
    with open_release_file(source) as payload, destination.open("xb") as draft:
        shutil.copyfileobj(payload, draft)
