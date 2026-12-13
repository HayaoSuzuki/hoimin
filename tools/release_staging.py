"""Claim and recover a marked directory on the destination filesystem."""

from __future__ import annotations

import ctypes
import errno
import hashlib
import os
import re
import stat
import sys
import uuid
from contextlib import ExitStack, contextmanager, suppress
from ctypes import wintypes
from dataclasses import dataclass
from typing import TYPE_CHECKING

if TYPE_CHECKING or bool(__package__):
    from .directory_lock import DirectoryLease, directory_lock
    from .release_file import open_release_file
else:
    from directory_lock import DirectoryLease, directory_lock
    from release_file import open_release_file

if TYPE_CHECKING:
    from collections.abc import Callable, Generator
    from pathlib import Path
    from typing import BinaryIO, Literal


DRAFT = "draft"
PUBLISH_PREFIX = ".publish-"
LINUX_RENAME_NOREPLACE = 1
MACOS_RENAME_EXCL = 4


@dataclass(frozen=True, slots=True)
class StageIdentity:
    directory: os.stat_result
    draft: os.stat_result | None = None


@contextmanager
def artifact_directory_lock(
    directory: Path, *, purpose: str, parent_fd: int | None = None
) -> Generator[DirectoryLease]:
    with ExitStack() as locks:
        try:
            lease = locks.enter_context(
                directory_lock(directory, blocking=False, parent_fd=parent_fd)
            )
        except BlockingIOError as error:
            msg = f"{purpose} operation already running in {directory}"
            raise BlockingIOError(msg) from error
        yield lease


@contextmanager
def hold_leased_parent(parent: Path, lease: DirectoryLease) -> Generator[None]:
    """Verify the stage parent and keep its Windows path open while using it."""
    with ExitStack() as handles:
        if sys.platform == "win32":
            handles.enter_context(hold_windows_entry(parent, directory=True))
        lease.require_current(parent)
        yield


def staging_entries(
    directory: Path,
    marker: str,
    filenames: tuple[str, ...],
    *,
    purpose: str,
    directory_fd: int | None = None,
) -> set[Path]:
    info = directory.lstat() if directory_fd is None else os.fstat(directory_fd)
    if not stat.S_ISDIR(info.st_mode) or (
        hasattr(info, "st_reparse_tag")
        and hasattr(stat, "IO_REPARSE_TAG_MOUNT_POINT")
        and info.st_reparse_tag == stat.IO_REPARSE_TAG_MOUNT_POINT
    ):
        msg = f"expected a regular staging directory at {directory}"
        raise ValueError(msg)
    if directory_fd is None:
        entries = set(directory.iterdir())
    else:
        with os.scandir(directory_fd) as listing:
            entries = {directory / entry.name for entry in listing}
    if entries and directory / marker not in entries:
        msg = f"missing {purpose} staging marker at {directory}"
        raise ValueError(msg)
    for entry in entries:
        info = (
            entry.lstat()
            if directory_fd is None
            else os.stat(entry.name, dir_fd=directory_fd, follow_symlinks=False)
        )
        if (
            entry.name not in (*filenames, marker)
            or not stat.S_ISREG(info.st_mode)
            or info.st_nlink != 1
            or (entry.name == marker and info.st_size != 0)
        ):
            msg = f"unexpected {purpose} staging entry at {entry}"
            raise ValueError(msg)
    return entries


def clear_staged_files(
    directory: Path, filenames: tuple[str, ...], *, directory_fd: int | None = None
) -> None:
    for filename in filenames:
        if directory_fd is not None:
            with suppress(FileNotFoundError):
                os.unlink(filename, dir_fd=directory_fd)
            continue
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


def directory_stage_path(output: Path, prefix: str) -> Path:
    name = os.fsencode(os.path.normcase(output.name))
    return output.parent / f"{prefix}{hashlib.sha256(name).hexdigest()}"


def claim_directory_stage(
    stage: Path, *, purpose: str, parent_fd: int | None
) -> StageIdentity:
    if parent_fd is None:
        stage.mkdir(mode=0o700)
    else:
        os.mkdir(stage.name, mode=0o700, dir_fd=parent_fd)
    return StageIdentity(
        regular_directory_identity(stage, purpose=purpose, directory_fd=parent_fd)
    )


def discard_directory_stage(
    marker: Path,
    *,
    purpose: str,
    discard_draft: Callable[[Path, os.stat_result, int | None], None],
    claim: StageIdentity | None = None,
    parent_fd: int | None = None,
) -> None:
    """Remove a recognized stage while the caller holds its parent's lease."""
    stage = marker.parent
    marker_name = marker.name
    staging_purpose = f"{purpose} staging"
    try:
        identity = regular_directory_identity(
            stage, purpose=staging_purpose, directory_fd=parent_fd
        )
    except FileNotFoundError:
        return
    if claim is not None:
        identity = claim.directory
    with open_draft_directory(
        stage, draft_receipt(identity), purpose=staging_purpose, parent_fd=parent_fd
    ) as fd:
        with os.scandir(stage if fd is None else fd) as listing:
            names = {entry.name for entry in listing}
        if names:
            draft_name = _staged_draft_name(names, marker, purpose=purpose)
            marker_info = _lstat_entry(marker, fd)
            if not stat.S_ISREG(marker_info.st_mode) or marker_info.st_nlink != 1:
                msg = f"invalid {purpose} staging marker at {marker}"
                raise ValueError(msg)
            receipt = read_draft_receipt(
                marker, purpose=purpose, directory_fd=fd, inspected=marker_info
            )
            if draft_name is not None:
                draft = stage / draft_name
                if draft_name != DRAFT and not receipt:
                    msg = f"missing {purpose} draft receipt for {draft}"
                    raise ValueError(msg)
                draft_identity = regular_directory_identity(
                    draft, purpose=f"{purpose} draft", directory_fd=fd
                )
                if receipt:
                    require_draft_receipt(
                        draft, receipt, draft_identity, purpose=purpose
                    )
                if claim is not None and claim.draft is not None:
                    require_draft_receipt(
                        draft,
                        draft_receipt(claim.draft),
                        draft_identity,
                        purpose=purpose,
                    )
                discard_draft(draft, draft_identity, fd)
            # Keep the marker until every owned entry has been removed.
            clear_staged_files(stage, (marker_name,), directory_fd=fd)
    remove_empty_directory(
        stage, identity, purpose=staging_purpose, parent_fd=parent_fd
    )


def _staged_draft_name(names: set[str], marker: Path, *, purpose: str) -> str | None:
    children = names - {marker.name}
    child = next(iter(children), None)
    valid_child = (
        child is None
        or child == DRAFT
        or (
            child.startswith(PUBLISH_PREFIX)
            and re.fullmatch(r"[0-9a-f]{32}", child.removeprefix(PUBLISH_PREFIX))
            is not None
        )
    )
    if marker.name not in names or len(children) > 1 or not valid_child:
        msg = f"unexpected contents in {purpose} staging directory {marker.parent}"
        raise ValueError(msg)
    return child


def require_unused_output(output: Path, *, parent_fd: int | None = None) -> None:
    try:
        _lstat_entry(output, parent_fd if output.name else None)
    except FileNotFoundError:
        return
    raise FileExistsError(errno.EEXIST, os.strerror(errno.EEXIST), str(output))


def _lstat_entry(path: Path, directory_fd: int | None) -> os.stat_result:
    if directory_fd is None:
        return path.lstat()
    return os.stat(path.name, dir_fd=directory_fd, follow_symlinks=False)


def regular_directory_identity(
    path: Path, *, purpose: str, directory_fd: int | None = None
) -> os.stat_result:
    info = _lstat_entry(path, directory_fd)
    junction = (
        hasattr(info, "st_reparse_tag")
        and hasattr(stat, "IO_REPARSE_TAG_MOUNT_POINT")
        and info.st_reparse_tag == stat.IO_REPARSE_TAG_MOUNT_POINT
    )
    if not stat.S_ISDIR(info.st_mode) or junction:
        msg = f"expected a regular {purpose} directory at {path}"
        raise ValueError(msg)
    return info


def require_directory_identity(
    path: Path,
    expected: os.stat_result,
    *,
    purpose: str,
    directory_fd: int | None = None,
) -> None:
    if not os.path.samestat(
        regular_directory_identity(path, purpose=purpose, directory_fd=directory_fd),
        expected,
    ):
        msg = f"{purpose} directory changed at {path}"
        raise ValueError(msg)


def remove_empty_directory(
    path: Path, expected: os.stat_result, *, purpose: str, parent_fd: int | None = None
) -> None:
    """Check and remove an empty entry in the same parent directory."""
    if sys.platform == "win32":
        with hold_windows_entry(path.parent, directory=True):
            require_directory_identity(path, expected, purpose=purpose)
            path.rmdir()
        return

    with ExitStack() as handles:
        if parent_fd is None:
            parent_fd = os.open(
                path.parent, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0)
            )
            handles.callback(os.close, parent_fd)
        require_directory_identity(
            path, expected, purpose=purpose, directory_fd=parent_fd
        )
        os.rmdir(path.name, dir_fd=parent_fd)


def draft_receipt(identity: os.stat_result) -> bytes:
    return f"{identity.st_dev}:{identity.st_ino}\n".encode("ascii")


def create_marked_draft(
    stage: Path,
    marker_name: str,
    stage_identity: os.stat_result,
    *,
    purpose: str,
    parent_fd: int | None = None,
) -> tuple[Path, os.stat_result]:
    draft = stage / DRAFT
    staging_purpose = f"{purpose} staging"
    with (
        open_draft_directory(
            stage,
            draft_receipt(stage_identity),
            purpose=staging_purpose,
            parent_fd=parent_fd,
        ) as fd,
        _open_exclusive_child(stage / marker_name, "xb", fd) as marker,
    ):
        if fd is None:
            draft.mkdir()
        else:
            os.mkdir(DRAFT, dir_fd=fd)
        identity = regular_directory_identity(
            draft, purpose=f"{purpose} draft", directory_fd=fd
        )
        marker.write(draft_receipt(identity))
    require_directory_identity(stage, stage_identity, purpose=staging_purpose)
    return draft, identity


def read_draft_receipt(
    marker: Path,
    *,
    purpose: str,
    directory_fd: int | None = None,
    inspected: os.stat_result | None = None,
) -> bytes:
    with open_release_file(
        marker, directory_fd=directory_fd, inspected=inspected
    ) as source:
        receipt = source.read(128)
    if receipt and re.fullmatch(rb"[0-9]{1,20}:[0-9]{1,20}\n", receipt) is None:
        msg = f"invalid {purpose} staging marker at {marker}"
        raise ValueError(msg)
    return receipt


def require_draft_receipt(
    draft: Path, receipt: bytes, identity: os.stat_result, *, purpose: str
) -> None:
    if receipt != draft_receipt(identity):
        msg = f"{purpose} draft directory changed at {draft}"
        raise ValueError(msg)


@contextmanager
def hold_windows_entry(path: Path, *, directory: bool) -> Generator[None]:
    if not (
        hasattr(ctypes, "WinDLL")
        and hasattr(ctypes, "WinError")
        and hasattr(ctypes, "get_last_error")
    ):
        msg = "Windows file handle APIs are unavailable"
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
    generic_read = 0x80000000
    list_directory = 0x1
    share_read = 0x1
    share_write = 0x2
    open_existing = 3
    backup_semantics = 0x02000000
    open_reparse_point = 0x00200000
    # A directory stays put during copying. A verified file also denies writes.
    access = list_directory if directory else generic_read
    share = share_read | share_write if directory else share_read
    flags = open_reparse_point | (backup_semantics if directory else 0)
    handle = create(str(path), access, share, None, open_existing, flags, None)
    if handle is None or handle == ctypes.c_void_p(-1).value:
        raise ctypes.WinError(ctypes.get_last_error())
    try:
        yield
    finally:
        if not close(handle):
            raise ctypes.WinError(ctypes.get_last_error())


@contextmanager
def open_draft_directory(
    draft: Path, receipt: bytes, *, purpose: str, parent_fd: int | None = None
) -> Generator[int | None]:
    """Bind access to an inspected POSIX directory or hold its Windows path."""
    if sys.platform == "win32":
        with (
            hold_windows_entry(draft.parent, directory=True),
            hold_windows_entry(draft, directory=True),
        ):
            identity = regular_directory_identity(draft, purpose=f"{purpose} draft")
            require_draft_receipt(draft, receipt, identity, purpose=purpose)
            yield None
        return

    flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0)
    directory = os.open(
        draft if parent_fd is None else draft.name, flags, dir_fd=parent_fd
    )
    try:
        require_draft_receipt(draft, receipt, os.fstat(directory), purpose=purpose)
        yield directory
    finally:
        os.close(directory)


@contextmanager
def open_draft_child(
    path: Path,
    receipt: bytes,
    *,
    purpose: str,
    mode: Literal["xb", "x+b"] = "xb",
) -> Generator[BinaryIO]:
    """Create a child exclusively inside the directory named by the receipt."""
    with (
        open_draft_directory(path.parent, receipt, purpose=purpose) as directory,
        _open_exclusive_child(path, mode, directory) as target,
    ):
        yield target


def _open_exclusive_child(
    path: Path, mode: Literal["xb", "x+b"], directory_fd: int | None
) -> BinaryIO:
    if directory_fd is None:
        return path.open(mode)

    def create_relative(_path: str, flags: int) -> int:
        return os.open(path.name, flags, 0o666, dir_fd=directory_fd)

    return open(path, mode, opener=create_relative)


def install_new_directory(
    source: Path,
    output: Path,
    *,
    expected_source: os.stat_result,
    expected_stage: os.stat_result,
    parent_fd: int | None,
) -> None:
    """Publish a complete directory without replacing even an empty destination."""
    with (
        open_draft_directory(
            source.parent,
            draft_receipt(expected_stage),
            purpose="staging",
            parent_fd=parent_fd,
        ) as stage_fd,
        ExitStack() as handles,
    ):
        require_directory_identity(
            source, expected_source, purpose="staging", directory_fd=stage_fd
        )
        if stage_fd is not None:
            handles.enter_context(
                open_draft_directory(
                    source,
                    draft_receipt(expected_source),
                    purpose="publication",
                    parent_fd=stage_fd,
                )
            )
        # Capture the name inside the stage so a substituted draft stays private.
        candidate = source.with_name(f"{PUBLISH_PREFIX}{uuid.uuid4().hex}")
        _rename_new_directory(source, candidate, stage_fd, stage_fd)
        try:
            require_directory_identity(
                candidate, expected_source, purpose="staging", directory_fd=stage_fd
            )
        except (OSError, ValueError) as failure:
            try:
                _rename_new_directory(candidate, source, stage_fd, stage_fd)
            except OSError as restore_error:
                failure.add_note(f"could not restore {candidate}: {restore_error}")
            raise
        _rename_new_directory(candidate, output, stage_fd, parent_fd)


def _rename_new_directory(
    source: Path, output: Path, stage_fd: int | None, parent_fd: int | None
) -> None:
    if sys.platform == "win32":
        source.rename(output)
        return
    if stage_fd is None or parent_fd is None:
        msg = "exclusive directory rename requires open staging and output parents"
        raise OSError(errno.EBADF, msg, str(output))
    source_name, output_name = os.fsencode(source.name), os.fsencode(output.name)
    if b"\0" in source_name or b"\0" in output_name:
        msg = "embedded null byte in staging pathname"
        raise ValueError(msg)
    libc = ctypes.CDLL(None, use_errno=True)
    if sys.platform.startswith("linux") and hasattr(libc, "renameat2"):
        rename = libc.renameat2
        flags = LINUX_RENAME_NOREPLACE
    elif sys.platform == "darwin":
        rename = libc.renameatx_np
        flags = MACOS_RENAME_EXCL
    else:
        msg = "exclusive directory rename is unavailable on this platform"
        raise OSError(errno.ENOTSUP, msg, str(output))
    rename.argtypes = [
        ctypes.c_int,
        ctypes.c_char_p,
        ctypes.c_int,
        ctypes.c_char_p,
        ctypes.c_uint,
    ]
    rename.restype = ctypes.c_int
    result = rename(stage_fd, source_name, parent_fd, output_name, flags)
    if result != 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), str(output))
