"""Capture Cargo SBOM in the build environment (stdlib only, Python 3.9+)."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import stat
import subprocess
from contextlib import suppress
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING or bool(__package__):
    from .cargo_lock_recovery import LOCK_STAGE, recover_cargo_lock, save_cargo_lock
    from .directory_lock import directory_lock, stage_lock
    from .release_staging import owned_stage
else:
    from cargo_lock_recovery import LOCK_STAGE, recover_cargo_lock, save_cargo_lock
    from directory_lock import directory_lock, stage_lock
    from release_staging import owned_stage

GENERATOR_VERSION = "0.5.7"
CAPTURE_MARKER = ".hoimin-sbom-capture"
CAPTURE_DRAFT = "capture.json"


def run(root: Path, *args: str) -> str:
    return subprocess.run(  # noqa: S603 -- Fixed build tools, argv without a shell.
        args, cwd=root, check=True, capture_output=True, encoding="utf-8", timeout=600
    ).stdout.strip()


def capture(root: Path, target: str, output: Path) -> None:
    root = root.resolve()
    # The generator shares sidecars and Cargo.lock with other release commands.
    with directory_lock(root):
        _capture(root, target, output)


def _stat_if_present(path: Path) -> os.stat_result | None:
    with suppress(FileNotFoundError, NotADirectoryError):
        return path.stat()
    return None


def _check_destination(output: Path, managed: list[Path]) -> None:
    output_info = _stat_if_present(output)
    # Reserve these names even before the generator creates its member files.
    output_paths = {
        (path.parent, path.name.casefold()) for path in (output, *output.parents)
    }
    for path in managed:
        canonical = path.resolve()
        info = _stat_if_present(canonical)
        if (
            (path.parent, path.name.casefold()) in output_paths
            or (canonical.parent, canonical.name.casefold()) in output_paths
            or (
                output_info is not None
                and info is not None
                and os.path.samestat(output_info, info)
            )
        ):
            msg = f"capture output conflicts with managed workspace path: {path}"
            raise ValueError(msg)


def _write_capture(output: Path, contents: str) -> None:
    output.parent.mkdir(parents=True, exist_ok=True)
    key = hashlib.sha256(os.fsencode(output.name.casefold())).hexdigest()
    directory = output.parent / f".release-sbom-capture-{key}"
    with (
        stage_lock(directory),
        owned_stage(
            directory, CAPTURE_MARKER, (CAPTURE_DRAFT,), purpose="SBOM capture"
        ),
    ):
        existing = _stat_if_present(output)
        if existing is not None and not stat.S_ISREG(existing.st_mode):
            msg = f"expected a regular SBOM capture output at {output}"
            raise ValueError(msg)
        draft = directory / CAPTURE_DRAFT
        draft.write_text(contents, encoding="utf-8")
        if draft.read_text(encoding="utf-8") != contents:
            msg = f"incomplete staged SBOM capture: {draft}"
            raise OSError(msg)
        if existing is not None:
            draft.chmod(stat.S_IMODE(existing.st_mode))
        draft.replace(output)


def _capture(root: Path, target: str, output: Path) -> None:
    lock = root / "Cargo.lock"
    # The generator emits one document per workspace member even with a manifest.
    generated = [
        root / "crates" / member / "hoimin-release-sbom.json"
        for member in (
            "hoimin-cli",
            "hoimin-core",
            "hoimin-python",
            "hoimin-budget-math",
        )
    ]
    output = output.resolve()
    managed = [lock, root / LOCK_STAGE, *generated]
    _check_destination(output, managed)
    recover_cargo_lock(root)
    lock_info = lock.lstat()
    if not stat.S_ISREG(lock_info.st_mode) or lock_info.st_nlink != 1:
        msg = f"expected an unshared regular Cargo.lock at {lock}"
        raise ValueError(msg)
    before = lock.read_bytes()
    for path in generated:
        path.unlink(missing_ok=True)
    save_cargo_lock(root, before, stat.S_IMODE(lock_info.st_mode))
    try:
        version = run(root, "cargo", "cyclonedx", "--version")
        if version != f"cargo-cyclonedx-cyclonedx {GENERATOR_VERSION}":
            msg = f"unexpected SBOM generator: {version}"
            raise ValueError(msg)
        run(
            root,
            "cargo",
            "metadata",
            "--locked",
            "--format-version",
            "1",
            "--no-default-features",
            "--filter-platform",
            target,
        )
        run(
            root,
            "cargo",
            "cyclonedx",
            "--manifest-path",
            "crates/hoimin-cli/Cargo.toml",
            "--format",
            "json",
            "--spec-version",
            "1.5",
            "--no-default-features",
            "--target",
            target,
            "--override-filename",
            "hoimin-release-sbom",
        )
        result = {
            "bom": json.loads(generated[0].read_text(encoding="utf-8")),
            "lock_sha256": hashlib.sha256(before).hexdigest(),
            "rustc": run(root, "rustc", "-vV"),
        }
        _check_destination(output, managed)
    finally:
        changed = recover_cargo_lock(root)
        for path in generated:
            path.unlink(missing_ok=True)
    if changed:
        msg = (
            "SBOM generation changed Cargo.lock; restored original and rejected output"
        )
        raise ValueError(msg)
    _write_capture(output, json.dumps(result) + "\n")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path.cwd())
    parser.add_argument("--target", required=True)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    capture(args.root, args.target, args.output)


if __name__ == "__main__":
    main()
