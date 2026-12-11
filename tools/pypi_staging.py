"""Ownership and recovery of PyPI drafts on the destination filesystem."""

from __future__ import annotations

import errno
import hashlib
import os
import shutil
import stat
import sys
from contextlib import contextmanager
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from collections.abc import Generator
    from pathlib import Path

if sys.platform == "win32":
    import ctypes
    from ctypes import wintypes
else:
    import fcntl


MARKER = ".hoimin-pypi-stage"
DRAFT = "draft"
WAIT_INFINITE = 0xFFFFFFFF
WAIT_OBJECT = 0
WAIT_ABANDONED = 0x80


if sys.platform == "win32":

    @contextmanager
    def staging_parent_lock(parent: Path) -> Generator[None]:
        if not (
            hasattr(ctypes, "WinDLL")
            and hasattr(ctypes, "WinError")
            and hasattr(ctypes, "get_last_error")
        ):
            msg = "Windows mutex APIs are unavailable"
            raise OSError(errno.ENOTSUP, msg, str(parent))
        identity = parent.stat()
        name = f"Global\\hoimin-pypi-stage-{identity.st_dev:x}-{identity.st_ino:x}"
        kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        create = kernel.CreateMutexW
        create.argtypes = [wintypes.LPVOID, wintypes.BOOL, wintypes.LPCWSTR]
        create.restype = wintypes.HANDLE
        wait = kernel.WaitForSingleObject
        wait.argtypes = [wintypes.HANDLE, wintypes.DWORD]
        wait.restype = wintypes.DWORD
        release = kernel.ReleaseMutex
        release.argtypes = [wintypes.HANDLE]
        release.restype = wintypes.BOOL
        close_handle = kernel.CloseHandle
        close_handle.argtypes = [wintypes.HANDLE]
        close_handle.restype = wintypes.BOOL
        handle = create(None, wintypes.BOOL(0), name)
        if not handle:
            raise ctypes.WinError(ctypes.get_last_error())
        try:
            # The caller inspects the stage after an abandoned mutex grants ownership.
            if wait(handle, WAIT_INFINITE) not in (WAIT_OBJECT, WAIT_ABANDONED):
                raise ctypes.WinError(ctypes.get_last_error())
            try:
                yield
            finally:
                if not release(handle):
                    raise ctypes.WinError(ctypes.get_last_error())
        finally:
            close_handle(handle)

else:

    @contextmanager
    def staging_parent_lock(parent: Path) -> Generator[None]:
        if not (
            hasattr(fcntl, "flock")
            and hasattr(fcntl, "LOCK_EX")
            and hasattr(fcntl, "LOCK_UN")
        ):
            msg = "exclusive directory locks are unavailable"
            raise OSError(errno.ENOTSUP, msg, str(parent))
        descriptor = os.open(parent, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX)
            try:
                yield
            finally:
                fcntl.flock(descriptor, fcntl.LOCK_UN)
        finally:
            os.close(descriptor)


def stage_path(output: Path) -> Path:
    name = os.fsencode(os.path.normcase(output.name))
    return output.parent / f".pypi-stage-{hashlib.sha256(name).hexdigest()}"


def discard_stage(stage: Path) -> None:
    """Reclaim a reserved stage under its parent's staging lock."""
    if not os.path.lexists(stage):
        return
    if not stat.S_ISDIR(stage.lstat().st_mode) or stage.is_junction():
        msg = f"expected a regular PyPI staging directory at {stage}"
        raise ValueError(msg)
    entries = set(stage.iterdir())
    marker = stage / MARKER
    draft = stage / DRAFT
    if entries:
        if marker not in entries or not entries <= {marker, draft}:
            msg = f"unexpected contents in PyPI staging directory {stage}"
            raise ValueError(msg)
        marker_info = marker.lstat()
        if (
            not stat.S_ISREG(marker_info.st_mode)
            or marker_info.st_nlink != 1
            or marker_info.st_size != 0
        ):
            msg = f"invalid PyPI staging marker at {marker}"
            raise ValueError(msg)
        if draft in entries:
            discard_draft(draft)
        # Remove the marker after the draft so interrupted cleanup is retryable.
        marker.unlink()
    stage.rmdir()


def discard_draft(draft: Path) -> None:
    if not stat.S_ISDIR(draft.lstat().st_mode) or draft.is_junction():
        msg = f"expected a regular PyPI draft directory at {draft}"
        raise ValueError(msg)
    for entry in draft.iterdir():
        info = entry.lstat()
        if (
            not entry.name.endswith((".whl", ".whl.slsa.attestation"))
            or not stat.S_ISREG(info.st_mode)
            or info.st_nlink != 1
        ):
            msg = f"unexpected PyPI staging entry at {entry}"
            raise ValueError(msg)
    shutil.rmtree(draft)


def reclaim_staging_output(output: Path) -> None:
    stage = stage_path(output)
    if os.path.lexists(stage):
        with staging_parent_lock(output.parent):
            discard_stage(stage)
