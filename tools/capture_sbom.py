"""Capture Cargo SBOM in the build environment (stdlib only)."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import stat
import subprocess
from contextlib import suppress
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import TYPE_CHECKING

if TYPE_CHECKING or bool(__package__):
    from .cargo_lock_recovery import LOCK_STAGE, recover_cargo_lock
    from .directory_lock import directory_lock, stage_lock
    from .release_staging import owned_stage
else:
    from cargo_lock_recovery import LOCK_STAGE, recover_cargo_lock
    from directory_lock import directory_lock, stage_lock
    from release_staging import owned_stage

GENERATOR_VERSION = "0.5.10"
CAPTURE_MARKER = ".hoimin-sbom-capture"
CAPTURE_DRAFT = "capture.json"
MEMBERS = ("hoimin-cli", "hoimin-core", "hoimin-python", "hoimin-budget-math")
SIDECAR = "hoimin-release-sbom.json"


def run(root: Path, *args: str) -> str:
    return subprocess.run(  # noqa: S603 -- Fixed build tools, argv without a shell.
        args, cwd=root, check=True, capture_output=True, encoding="utf-8", timeout=600
    ).stdout.strip()


def capture(root: Path, target: str, output: Path) -> None:
    root = root.resolve()
    # Capture and version stamping agree on one checkout snapshot.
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


def _copy_workspace(root: Path, workspace: Path, lock_bytes: bytes) -> None:
    # Cargo resolves workspace members and the pinned path dependencies here.
    for name in ("Cargo.toml", "rust-toolchain.toml"):
        source = root / name
        if source.is_file():
            shutil.copyfile(source, workspace / name)
    for name in ("crates", "vendor", ".cargo"):
        source = root / name
        if source.is_dir():
            shutil.copytree(source, workspace / name)
    (workspace / "Cargo.lock").write_bytes(lock_bytes)


def _generate(
    workspace: Path, checkout: Path, target: str, lock_bytes: bytes
) -> dict[str, object]:
    version = run(workspace, "cargo", "cyclonedx", "--version")
    if version != f"cargo-cyclonedx-cyclonedx {GENERATOR_VERSION}":
        msg = f"unexpected SBOM generator: {version}"
        raise ValueError(msg)
    run(
        workspace,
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
        workspace,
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
    sidecar = workspace / "crates" / "hoimin-cli" / SIDECAR
    # Keep Cargo's package IDs and dependency references based on the checkout.
    raw = sidecar.read_text(encoding="utf-8").replace(
        f"path+{workspace.as_uri()}/", f"path+{checkout.as_uri()}/"
    )
    bom = json.loads(raw)
    # cargo-cyclonedx 0.5.10 omits empty edge lists. Keep the release graph explicit.
    for row in bom.get("dependencies", []):
        row.setdefault("dependsOn", [])
    rustc = run(workspace, "rustc", "-vV")
    if not _matching_lock(workspace / "Cargo.lock", lock_bytes):
        msg = "SBOM generation changed the isolated Cargo.lock; rejected output"
        raise ValueError(msg)
    return {
        "bom": bom,
        "lock_sha256": hashlib.sha256(lock_bytes).hexdigest(),
        "rustc": rustc,
    }


def _matching_lock(path: Path, expected: bytes) -> bool:
    with suppress(FileNotFoundError):
        return stat.S_ISREG(path.lstat().st_mode) and path.read_bytes() == expected
    return False


def _capture(root: Path, target: str, output: Path) -> None:
    lock = root / "Cargo.lock"
    # Remove legacy sidecars before making the private workspace.
    sidecars = [root / "crates" / member / SIDECAR for member in MEMBERS]
    output = output.resolve()
    managed = [lock, root / LOCK_STAGE, *sidecars]
    _check_destination(output, managed)
    recover_cargo_lock(root)
    lock_info = lock.lstat()
    if not stat.S_ISREG(lock_info.st_mode) or lock_info.st_nlink != 1:
        msg = f"expected an unshared regular Cargo.lock at {lock}"
        raise ValueError(msg)
    before = lock.read_bytes()
    for path in sidecars:
        path.unlink(missing_ok=True)
    # A surviving Cargo subprocess can keep writing only to its own copy.
    with TemporaryDirectory(prefix="hoimin-sbom-") as temporary:
        workspace = Path(temporary).resolve()
        _copy_workspace(root, workspace, before)
        result = _generate(workspace, root, target, before)
    _check_destination(output, managed)
    if not _matching_lock(lock, before):
        msg = "checkout Cargo.lock changed during SBOM capture; rejected output"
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
