"""Ownership and recovery of PyPI drafts on the destination filesystem."""

from __future__ import annotations

import hashlib
import os
import shutil
import stat
import sys
from contextlib import ExitStack
from typing import TYPE_CHECKING

if TYPE_CHECKING or bool(__package__):
    from . import release_staging
    from .directory_lock import directory_lock
    from .release_file import open_release_file
else:
    import release_staging
    from directory_lock import directory_lock
    from release_file import open_release_file

if TYPE_CHECKING:
    from contextlib import AbstractContextManager
    from pathlib import Path
    from typing import BinaryIO


MARKER = ".hoimin-pypi-stage"
DRAFT = release_staging.DRAFT


def stage_path(output: Path) -> Path:
    return release_staging.directory_stage_path(output, ".pypi-stage-")


def discard_stage(
    stage: Path,
    *,
    claim: release_staging.StageIdentity | None = None,
    parent_fd: int | None = None,
) -> None:
    release_staging.discard_directory_stage(
        stage / MARKER,
        purpose="PyPI",
        discard_draft=discard_draft,
        claim=claim,
        parent_fd=parent_fd,
    )


def open_draft_file(path: Path, receipt: bytes) -> AbstractContextManager[BinaryIO]:
    return release_staging.open_draft_child(path, receipt, purpose="PyPI")


def copy_draft_file(source: Path, destination: Path, *, receipt: bytes) -> None:
    with (
        open_release_file(source) as payload,
        open_draft_file(destination, receipt) as draft,
    ):
        shutil.copyfileobj(payload, draft)


def _draft_entry_stats(
    draft: Path, *, directory_fd: int | None = None
) -> dict[str, os.stat_result]:
    if directory_fd is None:
        release_staging.regular_directory_identity(draft, purpose="PyPI draft")
    entries = {}
    with os.scandir(draft if directory_fd is None else directory_fd) as listing:
        for entry in listing:
            path = draft / entry.name
            info = (
                path.lstat()
                if directory_fd is None
                else entry.stat(follow_symlinks=False)
            )
            if (
                not entry.name.endswith((".whl", ".whl.slsa.attestation"))
                or not stat.S_ISREG(info.st_mode)
                or info.st_nlink != 1
            ):
                msg = f"unexpected PyPI staging entry at {path}"
                raise ValueError(msg)
            entries[entry.name] = info
    return entries


def draft_entries(draft: Path) -> set[str]:
    return set(_draft_entry_stats(draft))


def _file_version(info: os.stat_result) -> tuple[int, ...]:
    # A read can update access time without changing the verified file.
    # On Windows path stat reports creation time as ctime, unlike fstat.
    identity_time = info.st_ctime_ns
    if sys.platform == "win32" and hasattr(info, "st_birthtime_ns"):
        identity_time = info.st_birthtime_ns
    return (
        info.st_dev,
        info.st_ino,
        info.st_mode,
        info.st_nlink,
        info.st_size,
        info.st_mtime_ns,
        identity_time,
    )


def _require_file_version(
    path: Path, info: os.stat_result, expected: tuple[int, ...]
) -> None:
    if _file_version(info) != expected:
        msg = f"published PyPI file changed during verification: {path.name}"
        raise ValueError(msg)


def verify_published_files(
    output: Path,
    approved: dict[str, str],
    *,
    identity: os.stat_result,
    parent_fd: int | None = None,
) -> None:
    # Retain verified handles through the final inventory check so an unlinked
    # file cannot have its identity recycled within this pass.
    with (
        release_staging.open_draft_directory(
            output,
            release_staging.draft_receipt(identity),
            purpose="published PyPI",
            parent_fd=parent_fd,
        ) as directory_fd,
        ExitStack() as files,
    ):
        initial = _draft_entry_stats(output, directory_fd=directory_fd)
        if initial.keys() != approved.keys():
            msg = "published PyPI inventory differs from the approved bundle"
            raise ValueError(msg)
        versions = {name: _file_version(info) for name, info in initial.items()}
        for name, digest in approved.items():
            path = output / name
            if sys.platform == "win32":
                files.enter_context(
                    release_staging.hold_windows_entry(path, directory=False)
                )
            source = files.enter_context(
                open_release_file(path, directory_fd=directory_fd)
            )
            fd = source.fileno()
            _require_file_version(path, os.fstat(fd), versions[name])
            observed = hashlib.file_digest(source, "sha256").hexdigest()
            _require_file_version(path, os.fstat(fd), versions[name])
            if observed != digest:
                msg = f"published PyPI checksum mismatch: {name}"
                raise ValueError(msg)
        final = _draft_entry_stats(output, directory_fd=directory_fd)
        if final.keys() != approved.keys():
            msg = "published PyPI inventory changed during verification"
            raise ValueError(msg)
        for name, info in final.items():
            _require_file_version(output / name, info, versions[name])


def discard_draft(
    draft: Path, identity: os.stat_result, parent_fd: int | None = None
) -> None:
    with release_staging.open_draft_directory(
        draft,
        release_staging.draft_receipt(identity),
        purpose="PyPI",
        parent_fd=parent_fd,
    ) as fd:
        entries = _draft_entry_stats(draft, directory_fd=fd)
        release_staging.clear_staged_files(draft, tuple(entries), directory_fd=fd)
    release_staging.remove_empty_directory(
        draft, identity, purpose="PyPI draft", parent_fd=parent_fd
    )


def reclaim_staging_output(output: Path) -> None:
    stage = stage_path(output)
    if os.path.lexists(stage):
        with (
            directory_lock(output.parent) as lease,
            release_staging.hold_leased_parent(output.parent, lease),
        ):
            discard_stage(stage, parent_fd=lease.descriptor)
            lease.require_current(output.parent)
