"""Exclusive local filesystem leases for release operations."""

from __future__ import annotations

import errno
import os
import stat
import sys
from contextlib import ExitStack, contextmanager, suppress
from dataclasses import dataclass
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from collections.abc import Generator
    from contextlib import AbstractContextManager
    from pathlib import Path

if sys.platform == "win32":
    import ctypes
    from ctypes import wintypes
else:
    import fcntl


WAIT_INFINITE = 0xFFFFFFFF
WAIT_OBJECT = 0
WAIT_ABANDONED = 0x80
WAIT_TIMEOUT = 0x102


class DirectoryReplacedError(OSError):
    """The acquired lease covers an object that is no longer at the path."""


@dataclass(frozen=True, slots=True)
class DirectoryLease:
    identity: os.stat_result
    descriptor: int | None

    def require_current(
        self,
        path: Path,
        *,
        follow_symlinks: bool = True,
        parent_fd: int | None = None,
    ) -> None:
        current = (
            path.stat(follow_symlinks=follow_symlinks)
            if parent_fd is None
            else os.stat(path.name, dir_fd=parent_fd, follow_symlinks=follow_symlinks)
        )
        if not os.path.samestat(self.identity, current):
            msg = "directory changed while using its lock"
            raise DirectoryReplacedError(errno.ESTALE, msg, str(path))


if sys.platform == "win32":

    @contextmanager
    def _windows_lock(
        directory: Path, *, blocking: bool, slot: str = ""
    ) -> Generator[DirectoryLease]:
        if not (
            hasattr(ctypes, "WinDLL")
            and hasattr(ctypes, "WinError")
            and hasattr(ctypes, "get_last_error")
        ):
            msg = "Windows mutex APIs are unavailable"
            raise OSError(errno.ENOTSUP, msg, str(directory))
        identity = directory.stat()
        if not stat.S_ISDIR(identity.st_mode):
            msg = "expected a directory"
            raise NotADirectoryError(errno.ENOTDIR, msg, str(directory))
        name = f"Global\\hoimin-directory-{identity.st_dev:x}-{identity.st_ino:x}"
        if slot:
            name += f"-{slot}"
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
            result = wait(handle, WAIT_INFINITE if blocking else 0)
            if result == WAIT_TIMEOUT:
                msg = "directory lock is held"
                raise BlockingIOError(errno.EWOULDBLOCK, msg, str(directory))
            if result not in (WAIT_OBJECT, WAIT_ABANDONED):
                raise ctypes.WinError(ctypes.get_last_error())
            try:
                lease = DirectoryLease(identity, None)
                lease.require_current(directory)
                yield lease
            finally:
                if not release(handle):
                    raise ctypes.WinError(ctypes.get_last_error())
        finally:
            close_handle(handle)


else:

    @contextmanager
    def _posix_lock(
        directory: Path,
        *,
        blocking: bool,
        follow_symlinks: bool = True,
        parent_fd: int | None = None,
    ) -> Generator[DirectoryLease]:
        if not (
            hasattr(fcntl, "flock")
            and hasattr(fcntl, "LOCK_EX")
            and hasattr(fcntl, "LOCK_NB")
        ):
            msg = "exclusive directory locks are unavailable"
            raise OSError(errno.ENOTSUP, msg, str(directory))
        flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0)
        if not follow_symlinks:
            flags |= getattr(os, "O_NOFOLLOW", 0)
        descriptor = os.open(
            directory if parent_fd is None else directory.name, flags, dir_fd=parent_fd
        )
        try:
            operation = fcntl.LOCK_EX
            if not blocking:
                operation |= fcntl.LOCK_NB
            fcntl.flock(descriptor, operation)
            lease = DirectoryLease(os.fstat(descriptor), descriptor)
            lease.require_current(
                directory, follow_symlinks=follow_symlinks, parent_fd=parent_fd
            )
            yield lease
        finally:
            os.close(descriptor)


def directory_lock(
    directory: Path, *, blocking: bool = True, parent_fd: int | None = None
) -> AbstractContextManager[DirectoryLease]:
    """Lock a physical directory and expose its identity while the lock is held."""
    if sys.platform == "win32":
        return _windows_lock(directory, blocking=blocking)
    return _posix_lock(
        directory,
        blocking=blocking,
        follow_symlinks=parent_fd is None,
        parent_fd=parent_fd,
    )


@contextmanager
def stage_lock(stage: Path, *, blocking: bool = True) -> Generator[None]:
    """Lock a reserved stage that each caller removes when finished."""
    if sys.platform == "win32":
        # The name remains stable across stage removal and recreation.
        with _windows_lock(stage.parent, blocking=blocking, slot=stage.name):
            yield
        return

    with ExitStack() as lease:
        while True:
            with suppress(FileExistsError):
                stage.mkdir(mode=0o700)
            try:
                if not stat.S_ISDIR(stage.lstat().st_mode):
                    msg = f"expected a regular staging directory at {stage}"
                    raise ValueError(msg)
                lease.enter_context(
                    _posix_lock(stage, blocking=blocking, follow_symlinks=False)
                )
            except (FileNotFoundError, DirectoryReplacedError):
                # A previous owner removed the stage while we were acquiring it.
                continue
            break
        yield
