"""Keep a recoverable Cargo.lock snapshot while release tools use the checkout."""

from __future__ import annotations

import os
import stat
from typing import TYPE_CHECKING

if TYPE_CHECKING or bool(__package__):
    from .release_staging import clear_staged_files, staging_entries
else:
    from release_staging import clear_staged_files, staging_entries

if TYPE_CHECKING:
    from pathlib import Path

LOCK_STAGE = ".release-sbom-lock"
LOCK_MARKER = ".hoimin-sbom-lock"
LOCK_SNAPSHOT = "original"
SNAPSHOT_DRAFT = "snapshot.tmp"
RESTORE_DRAFT = "restore.tmp"
LOCK_FILES = (RESTORE_DRAFT, SNAPSHOT_DRAFT, LOCK_SNAPSHOT)


def _write_draft(path: Path, data: bytes, mode: int) -> None:
    path.write_bytes(data)
    if path.read_bytes() != data:
        msg = f"incomplete staged Cargo.lock at {path}"
        raise OSError(msg)
    path.chmod(mode)


def save_cargo_lock(root: Path, original: bytes, mode: int) -> None:
    """Commit the original bytes under the checkout lease before invoking Cargo."""
    stage = root / LOCK_STAGE
    stage.mkdir(mode=0o700)
    (stage / LOCK_MARKER).touch(exist_ok=False)
    draft = stage / SNAPSHOT_DRAFT
    _write_draft(draft, original, mode)
    draft.replace(stage / LOCK_SNAPSHOT)


def _restore_snapshot(lock: Path, snapshot: Path) -> bool:
    original = snapshot.read_bytes()
    try:
        unchanged = stat.S_ISREG(lock.lstat().st_mode) and lock.read_bytes() == original
    except FileNotFoundError:
        unchanged = False
    if unchanged:
        return False
    stage = snapshot.parent
    clear_staged_files(stage, (RESTORE_DRAFT,))
    draft = stage / RESTORE_DRAFT
    _write_draft(draft, original, stat.S_IMODE(snapshot.stat().st_mode))
    draft.replace(lock)
    return True


def recover_cargo_lock(root: Path) -> bool:
    """Restore a committed snapshot under the checkout lease before retiring it."""
    stage = root / LOCK_STAGE
    if not os.path.lexists(stage):
        return False
    entries = staging_entries(stage, LOCK_MARKER, LOCK_FILES, purpose="Cargo.lock")
    snapshot = stage / LOCK_SNAPSHOT
    restored = snapshot in entries and _restore_snapshot(root / "Cargo.lock", snapshot)
    # The original snapshot remains available during any failed restoration.
    clear_staged_files(stage, LOCK_FILES)
    (stage / LOCK_MARKER).unlink(missing_ok=True)
    stage.rmdir()
    return restored
