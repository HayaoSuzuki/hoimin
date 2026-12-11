"""Ownership and recovery of PyPI drafts on the destination filesystem."""

from __future__ import annotations

import hashlib
import os
import shutil
import stat
from typing import TYPE_CHECKING

if TYPE_CHECKING or bool(__package__):
    from .directory_lock import directory_lock
else:
    from directory_lock import directory_lock

if TYPE_CHECKING:
    from pathlib import Path


MARKER = ".hoimin-pypi-stage"
DRAFT = "draft"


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
        with directory_lock(output.parent):
            discard_stage(stage)
