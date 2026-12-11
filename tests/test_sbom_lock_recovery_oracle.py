from __future__ import annotations

import hashlib
import json
import shutil
import sys
import tomllib
from pathlib import Path
from typing import TypedDict

import pytest
from test_release import command, release

from tools.cargo_lock_recovery import (
    LOCK_MARKER,
    LOCK_SNAPSHOT,
    LOCK_STAGE,
    RESTORE_DRAFT,
    SNAPSHOT_DRAFT,
)
from tools.release_version import VERSION_FILES

ROOT = Path(__file__).resolve().parents[1]
ORIGINAL = b"original Cargo.lock content\n"
CHANGED = b"Cargo rewrote the lock\n"
VERSION = "1.2.3-dev.1172"
PREFIX_LENGTH = 5

CAPTURE = """\
import os
import sys
from pathlib import Path
from unittest.mock import patch

from tools import capture_sbom
from tools.cargo_lock_recovery import (
    LOCK_MARKER, LOCK_SNAPSHOT, LOCK_STAGE, RESTORE_DRAFT, SNAPSHOT_DRAFT,
    recover_cargo_lock,
)

root = Path(sys.argv[1])
cut = sys.argv[2]
lock = root / "Cargo.lock"
write = Path.write_bytes
replace = Path.replace

def generate(project, *args):
    if args == ("cargo", "cyclonedx", "--version"):
        return f"cargo-cyclonedx-cyclonedx {capture_sbom.GENERATOR_VERSION}"
    if args[:2] == ("cargo", "cyclonedx"):
        if cut == "during-cargo-delete":
            lock.unlink()
            os._exit(73)
        if cut != "retry":
            lock.write_bytes(b"Cargo rewrote the lock\\n")
            if cut == "during-cargo-change":
                os._exit(73)
        path = project / "crates/hoimin-cli/hoimin-release-sbom.json"
        path.write_bytes(b'{"bomFormat":"CycloneDX"}')
    return "rustc fixture"

def interrupt_write(path, data):
    if ((cut == "during-snapshot" and path.name == SNAPSHOT_DRAFT)
            or (cut == "during-restore" and path.name == RESTORE_DRAFT)):
        write(path, data[:5])
        os._exit(73)
    return write(path, data)

def interrupt_replace(path, dest):
    if path.name == RESTORE_DRAFT and cut == "before-lock-replace":
        os._exit(73)
    result = replace(path, dest)
    if path.name == RESTORE_DRAFT and cut == "after-lock-replace":
        os._exit(73)
    return result

with (
    patch.object(capture_sbom, "run", side_effect=generate),
    patch.object(Path, "write_bytes", autospec=True, side_effect=interrupt_write),
    patch.object(Path, "replace", autospec=True, side_effect=interrupt_replace),
):
    if cut == "retry":
        capture_sbom.capture(root, "fixture", root / "capture.json")
    else:
        # Recreate the on-disk protocol of pre-isolation capture processes.
        stage = root / LOCK_STAGE
        stage.mkdir()
        (stage / LOCK_MARKER).touch()
        draft = stage / SNAPSHOT_DRAFT
        draft.write_bytes(lock.read_bytes())
        draft.replace(stage / LOCK_SNAPSHOT)
        generate(root, "cargo", "cyclonedx", "--manifest-path")
        recover_cargo_lock(root)
"""


class Observation(TypedDict):
    live: str
    snapshot: str
    draft: str


class Fixture(TypedDict):
    schema: int
    cut: str
    stamp: bool
    after_exit: Observation
    after_retry: Observation


def recovery_cases() -> list[object]:
    path = ROOT / "formal/HoiminOracle/corpus/sbom-capture.jsonl"
    rows = (json.loads(line) for line in path.read_text(encoding="utf-8").splitlines())
    return [
        pytest.param(row, id=row["id"])
        for row in rows
        if row["mode"] == "lock-recovery"
    ]


def observe_checkout(checkout: Path, original: bytes) -> Observation:
    lock = checkout / "Cargo.lock"
    live = "missing"
    if lock.exists():
        contents = lock.read_bytes()
        if contents == original:
            live = "original"
        elif contents == CHANGED:
            live = "changed"
        else:
            packages = tomllib.loads(contents.decode(encoding="utf-8"))["package"]
            (cli,) = (item for item in packages if item["name"] == "hoimin-cli")
            assert cli["version"] == VERSION
            live = "stamped"

    snapshot = draft = "absent"
    stage = checkout / LOCK_STAGE
    if stage.exists():
        expected = {stage / LOCK_MARKER}
        assert (stage / LOCK_MARKER).read_bytes() == b""
        committed = stage / LOCK_SNAPSHOT
        writing = stage / SNAPSHOT_DRAFT
        restoring = stage / RESTORE_DRAFT
        if committed.exists():
            assert committed.read_bytes() == original
            expected.add(committed)
            snapshot = "committed"
        if writing.exists():
            assert writing.read_bytes() == original[:PREFIX_LENGTH]
            expected.add(writing)
            snapshot = "prefix"
        if restoring.exists():
            data = restoring.read_bytes()
            assert data in (original, original[:PREFIX_LENGTH])
            expected.add(restoring)
            draft = "complete" if data == original else "prefix"
        assert set(stage.iterdir()) == expected
    return {"live": live, "snapshot": snapshot, "draft": draft}


@pytest.mark.parametrize("fixture", recovery_cases())
def test_legacy_capture_snapshot_is_recovered_by_current_tools(
    tmp_path: Path, fixture: Fixture
) -> None:
    assert fixture["schema"] == 1
    checkout = tmp_path.resolve()
    lock = checkout / "Cargo.lock"
    if fixture["stamp"]:
        for name in VERSION_FILES:
            shutil.copyfile(ROOT / name, checkout / name)
    else:
        lock.write_bytes(ORIGINAL)
    original = lock.read_bytes()
    (checkout / "crates/hoimin-cli").mkdir(parents=True)

    crashed = command(
        sys.executable, "-c", CAPTURE, str(checkout), fixture["cut"], cwd=ROOT
    )
    output = checkout / "capture.json"

    assert crashed.returncode == 73, crashed.stderr
    assert observe_checkout(checkout, original) == fixture["after_exit"]
    assert not output.exists()

    if fixture["stamp"]:
        stamped = release(checkout, "set-version", VERSION)
        assert stamped.returncode == 0, stamped.stderr
        assert observe_checkout(checkout, original) == fixture["after_retry"]
    retried = command(sys.executable, "-c", CAPTURE, str(checkout), "retry", cwd=ROOT)
    assert retried.returncode == 0, retried.stderr
    assert observe_checkout(checkout, original) == fixture["after_retry"]
    assert (
        json.loads(output.read_bytes())["lock_sha256"]
        == hashlib.sha256(lock.read_bytes()).hexdigest()
    )


def test_capture_refuses_an_unmarked_lock_snapshot(tmp_path: Path) -> None:
    checkout = tmp_path.resolve()
    lock = checkout / "Cargo.lock"
    lock.write_bytes(ORIGINAL)
    stage = checkout / LOCK_STAGE
    stage.mkdir()
    unowned = stage / LOCK_SNAPSHOT
    unowned.write_bytes(CHANGED)

    result = command(sys.executable, "-c", CAPTURE, str(checkout), "retry", cwd=ROOT)

    assert result.returncode != 0
    assert "missing Cargo.lock staging marker" in result.stderr
    assert lock.read_bytes() == ORIGINAL
    assert unowned.read_bytes() == CHANGED
