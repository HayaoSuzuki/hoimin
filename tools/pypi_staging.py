"""Ownership and recovery of PyPI drafts on the destination filesystem."""

from __future__ import annotations

import os
import re
import shutil
import stat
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


def _validate_draft_receipt(marker: Path) -> None:
    with open_release_file(marker) as source:
        receipt = source.read(128)
    # Empty markers from older runs and exits before creating the draft are valid.
    if not receipt:
        return
    if re.fullmatch(rb"[0-9]{1,20}:[0-9]{1,20}\n", receipt) is None:
        msg = f"invalid PyPI staging marker at {marker}"
        raise ValueError(msg)
    draft = marker.parent / DRAFT
    if os.path.lexists(draft):
        identity = release_staging.regular_directory_identity(
            draft, purpose="PyPI draft"
        )
        if receipt != draft_receipt(identity):
            msg = f"PyPI draft directory changed at {draft}"
            raise ValueError(msg)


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


def discard_draft(draft: Path) -> None:
    draft_entries(draft)
    shutil.rmtree(draft)


def reclaim_staging_output(output: Path) -> None:
    stage = stage_path(output)
    if os.path.lexists(stage):
        with directory_lock(output.parent):
            discard_stage(stage)
