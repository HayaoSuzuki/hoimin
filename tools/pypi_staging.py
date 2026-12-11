"""Ownership and recovery of PyPI drafts on the destination filesystem."""

from __future__ import annotations

import os
import shutil
import stat
from typing import TYPE_CHECKING

if TYPE_CHECKING or bool(__package__):
    from . import release_staging
    from .directory_lock import directory_lock
else:
    import release_staging
    from directory_lock import directory_lock

if TYPE_CHECKING:
    from pathlib import Path


MARKER = ".hoimin-pypi-stage"
DRAFT = release_staging.DRAFT


def stage_path(output: Path) -> Path:
    return release_staging.directory_stage_path(output, ".pypi-stage-")


def discard_stage(stage: Path) -> None:
    release_staging.discard_directory_stage(
        stage, marker_name=MARKER, purpose="PyPI", discard_draft=discard_draft
    )


def draft_entries(draft: Path) -> set[str]:
    if not stat.S_ISDIR(draft.lstat().st_mode) or draft.is_junction():
        msg = f"expected a regular PyPI draft directory at {draft}"
        raise ValueError(msg)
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


def discard_draft(draft: Path) -> None:
    draft_entries(draft)
    shutil.rmtree(draft)


def reclaim_staging_output(output: Path) -> None:
    stage = stage_path(output)
    if os.path.lexists(stage):
        with directory_lock(output.parent):
            discard_stage(stage)
