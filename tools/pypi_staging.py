"""Ownership and recovery of PyPI drafts on the destination filesystem."""

from __future__ import annotations

import ctypes
import errno
import os
import re
import shutil
import stat
import sys
from contextlib import contextmanager
from ctypes import wintypes
from typing import TYPE_CHECKING

if TYPE_CHECKING or bool(__package__):
    from . import release_staging
    from .directory_lock import directory_lock
    from .release_file import digest_release_file, open_release_file
else:
    import release_staging
    from directory_lock import directory_lock
    from release_file import digest_release_file, open_release_file

if TYPE_CHECKING:
    from collections.abc import Generator
    from io import BufferedWriter
    from pathlib import Path


MARKER = ".hoimin-pypi-stage"
DRAFT = release_staging.DRAFT


def stage_path(output: Path) -> Path:
    return release_staging.directory_stage_path(output, ".pypi-stage-")


def discard_stage(stage: Path) -> None:
    release_staging.discard_directory_stage(
        stage,
        marker_name=MARKER,
        purpose="PyPI",
        discard_draft=discard_draft,
        validate_marker=_validate_draft_receipt,
    )


def draft_receipt(identity: os.stat_result) -> bytes:
    return f"{identity.st_dev}:{identity.st_ino}\n".encode("ascii")


def _read_draft_receipt(marker: Path) -> bytes:
    with open_release_file(marker) as source:
        receipt = source.read(128)
    if receipt and re.fullmatch(rb"[0-9]{1,20}:[0-9]{1,20}\n", receipt) is None:
        msg = f"invalid PyPI staging marker at {marker}"
        raise ValueError(msg)
    return receipt


def _require_receipt(draft: Path, receipt: bytes, identity: os.stat_result) -> None:
    if receipt != draft_receipt(identity):
        msg = f"PyPI draft directory changed at {draft}"
        raise ValueError(msg)


def _validate_draft_receipt(marker: Path) -> None:
    receipt = _read_draft_receipt(marker)
    draft = marker.parent / DRAFT
    # Empty legacy markers still permit recovery of a recognized draft.
    if receipt and os.path.lexists(draft):
        identity = release_staging.regular_directory_identity(
            draft, purpose="PyPI draft"
        )
        _require_receipt(draft, receipt, identity)


@contextmanager
def _hold_windows_directory(path: Path) -> Generator[None]:
    if not (
        hasattr(ctypes, "WinDLL")
        and hasattr(ctypes, "WinError")
        and hasattr(ctypes, "get_last_error")
    ):
        msg = "Windows directory handle APIs are unavailable"
        raise OSError(errno.ENOTSUP, msg, str(path))
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    create = kernel.CreateFileW
    create.argtypes = (
        wintypes.LPCWSTR,
        wintypes.DWORD,
        wintypes.DWORD,
        wintypes.LPVOID,
        wintypes.DWORD,
        wintypes.DWORD,
        wintypes.HANDLE,
    )
    create.restype = wintypes.HANDLE
    close = kernel.CloseHandle
    close.argtypes = (wintypes.HANDLE,)
    close.restype = wintypes.BOOL
    share_read_write = 0x3  # Omit FILE_SHARE_DELETE to hold the directory name.
    open_existing = 3
    directory_no_reparse = 0x02200000
    handle = create(
        str(path), 0, share_read_write, None, open_existing, directory_no_reparse, None
    )
    if handle is None or handle == ctypes.c_void_p(-1).value:
        raise ctypes.WinError(ctypes.get_last_error())
    try:
        yield
    finally:
        if not close(handle):
            raise ctypes.WinError(ctypes.get_last_error())


@contextmanager
def open_draft_file(path: Path) -> Generator[BufferedWriter]:
    """Create a child exclusively inside the directory named by the receipt."""
    draft = path.parent
    receipt = _read_draft_receipt(draft.parent / MARKER)
    if sys.platform == "win32":
        with _hold_windows_directory(draft.parent), _hold_windows_directory(draft):
            identity = release_staging.regular_directory_identity(
                draft, purpose="PyPI draft"
            )
            _require_receipt(draft, receipt, identity)
            with path.open("xb") as target:
                yield target
        return

    flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0)
    directory = os.open(draft, flags)
    try:
        _require_receipt(draft, receipt, os.fstat(directory))

        def create_relative(_path: str, flags: int) -> int:
            return os.open(path.name, flags, 0o666, dir_fd=directory)

        with open(path, "xb", opener=create_relative) as target:
            yield target
    finally:
        os.close(directory)


def copy_draft_file(source: Path, destination: Path) -> None:
    with open_release_file(source) as payload, open_draft_file(destination) as draft:
        shutil.copyfileobj(payload, draft)


def draft_entries(draft: Path) -> set[str]:
    release_staging.regular_directory_identity(draft, purpose="PyPI draft")
    names = set()
    for entry in draft.iterdir():
        info = entry.lstat()
        if (
            not entry.name.endswith((".whl", ".whl.slsa.attestation"))
            or not stat.S_ISREG(info.st_mode)
            or info.st_nlink != 1
        ):
            msg = f"unexpected PyPI staging entry at {entry}"
            raise ValueError(msg)
        names.add(entry.name)
    return names


def verify_published_files(output: Path, approved: dict[str, str]) -> None:
    if draft_entries(output) != approved.keys():
        msg = "published PyPI inventory differs from the approved bundle"
        raise ValueError(msg)
    for name, digest in approved.items():
        if digest_release_file(output / name) != digest:
            msg = f"published PyPI checksum mismatch: {name}"
            raise ValueError(msg)
    if draft_entries(output) != approved.keys():
        msg = "published PyPI inventory changed during verification"
        raise ValueError(msg)


def discard_draft(draft: Path) -> None:
    draft_entries(draft)
    shutil.rmtree(draft)


def reclaim_staging_output(output: Path) -> None:
    stage = stage_path(output)
    if os.path.lexists(stage):
        with directory_lock(output.parent):
            discard_stage(stage)
