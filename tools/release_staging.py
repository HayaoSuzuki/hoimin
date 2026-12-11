"""Claim and recover a marked directory on the destination filesystem."""

from __future__ import annotations

import os
import stat
from contextlib import ExitStack, contextmanager
from typing import TYPE_CHECKING

if TYPE_CHECKING or bool(__package__):
    from .directory_lock import directory_lock
else:
    from directory_lock import directory_lock

if TYPE_CHECKING:
    from collections.abc import Generator
    from pathlib import Path


@contextmanager
def artifact_directory_lock(directory: Path, *, purpose: str) -> Generator[None]:
    with ExitStack() as lease:
        try:
            lease.enter_context(directory_lock(directory, blocking=False))
        except BlockingIOError as error:
            msg = f"{purpose} operation already running in {directory}"
            raise BlockingIOError(msg) from error
        yield


def staging_entries(
    directory: Path, marker: str, filenames: tuple[str, ...], *, purpose: str
) -> set[Path]:
    info = directory.lstat()
    if not stat.S_ISDIR(info.st_mode) or (
        hasattr(info, "st_reparse_tag")
        and hasattr(stat, "IO_REPARSE_TAG_MOUNT_POINT")
        and info.st_reparse_tag == stat.IO_REPARSE_TAG_MOUNT_POINT
    ):
        msg = f"expected a regular staging directory at {directory}"
        raise ValueError(msg)
    entries = set(directory.iterdir())
    if entries and directory / marker not in entries:
        msg = f"missing {purpose} staging marker at {directory}"
        raise ValueError(msg)
    for entry in entries:
        info = entry.lstat()
        if (
            entry.name not in (*filenames, marker)
            or not stat.S_ISREG(info.st_mode)
            or info.st_nlink != 1
            or (entry.name == marker and info.st_size != 0)
        ):
            msg = f"unexpected {purpose} staging entry at {entry}"
            raise ValueError(msg)
    return entries


def clear_staged_files(directory: Path, filenames: tuple[str, ...]) -> None:
    for filename in filenames:
        path = directory / filename
        try:
            path.unlink(missing_ok=True)
        except PermissionError:
            if os.name != "nt":
                raise
            # A draft can inherit a read-only destination's mode.
            path.chmod(stat.S_IWRITE)
            path.unlink()


@contextmanager
def owned_stage(
    directory: Path, marker: str, filenames: tuple[str, ...], *, purpose: str
) -> Generator[Path]:
    """Open the reserved directory while holding the caller's lock."""
    directory.mkdir(mode=0o700, exist_ok=True)
    entries = staging_entries(directory, marker, filenames, purpose=purpose)
    if entries:
        clear_staged_files(directory, filenames)
    else:
        # The marker exists before any draft and is removed after the last one.
        (directory / marker).touch(exist_ok=False)
    try:
        yield directory
    finally:
        clear_staged_files(directory, filenames)
        (directory / marker).unlink()
        directory.rmdir()
