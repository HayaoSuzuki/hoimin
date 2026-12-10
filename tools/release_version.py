"""Update the release version in the checkout's TOML manifests and lockfiles."""

from __future__ import annotations

import os
import stat
from contextlib import contextmanager
from pathlib import Path
from typing import TYPE_CHECKING

import tomlkit
from filelock import FileLock, Timeout
from tomlkit.container import OutOfOrderTableProxy
from tomlkit.items import InlineTable, Table

if TYPE_CHECKING:
    from collections.abc import Generator

    from tomlkit.toml_document import TOMLDocument

VERSION_FILES = ("Cargo.toml", "pyproject.toml", "Cargo.lock", "uv.lock")
CARGO_PACKAGES = {"hoimin-cli", "hoimin-budget-math", "hoimin-core", "hoimin-python"}
VERSION_STAGE = ".release-versions-stage"
VERSION_STAGE_MARKER = ".hoimin-release-version"
type TomlTable = Table | InlineTable | OutOfOrderTableProxy


def table(value: object, location: str) -> TomlTable:
    if not isinstance(value, Table | InlineTable | OutOfOrderTableProxy):
        msg = f"expected a TOML table at {location}"
        raise ValueError(msg)  # noqa: TRY004 -- Invalid file contents.
    return value


def set_field(target: TomlTable, version: str, location: str) -> None:
    current = target.get("version")
    if not isinstance(current, str) or not current:
        msg = f"expected a nonempty TOML version string at {location}"
        raise ValueError(msg)
    if current != version:
        target["version"] = version


def set_packages(
    document: TOMLDocument, names: set[str], version: str, filename: str
) -> None:
    packages = document.get("package")
    if not isinstance(packages, list):
        msg = f"expected package records in {filename}"
        raise ValueError(msg)  # noqa: TRY004 -- Invalid file contents.
    remaining = names.copy()
    for package in packages:
        record = table(package, f"{filename} package record")
        name = record.get("name")
        if not isinstance(name, str):
            msg = f"expected a package name in {filename}"
            raise ValueError(msg)  # noqa: TRY004 -- Invalid file contents.
        if name in names:
            if name not in remaining:
                msg = f"duplicate package {name!r} in {filename}"
                raise ValueError(msg)
            set_field(record, version, f"{filename} package {name!r}")
            remaining.remove(name)
    if remaining:
        msg = f"missing packages in {filename}: {', '.join(sorted(remaining))}"
        raise ValueError(msg)


def clear_staged_files(stage: Path) -> None:
    for filename in VERSION_FILES:
        path = stage / filename
        try:
            path.unlink(missing_ok=True)
        except PermissionError:
            if os.name != "nt":
                raise
            # Drafts inherit the destination's mode before replacement.
            path.chmod(stat.S_IWRITE)
            path.unlink()


@contextmanager
def version_stage(root: Path) -> Generator[Path]:
    """Reuse the reserved directory while holding the checkout lock."""
    stage = root / VERSION_STAGE
    stage.mkdir(mode=0o700, exist_ok=True)
    marker = stage / VERSION_STAGE_MARKER
    if not stat.S_ISDIR(stage.lstat().st_mode) or stage.is_junction():
        msg = f"expected a regular staging directory at {stage}"
        raise ValueError(msg)
    entries = set(stage.iterdir())
    if entries and marker not in entries:
        msg = f"missing version staging marker at {stage}"
        raise ValueError(msg)
    for entry in entries:
        info = entry.lstat()
        if (
            entry.name not in (*VERSION_FILES, VERSION_STAGE_MARKER)
            or not stat.S_ISREG(info.st_mode)
            or info.st_nlink != 1
            or (entry == marker and info.st_size != 0)
        ):
            msg = f"unexpected version staging entry at {entry}"
            raise ValueError(msg)
    if entries:
        clear_staged_files(stage)
    else:
        # The marker exists before any draft and is removed after the last one.
        marker.touch(exist_ok=False)
    try:
        yield stage
    finally:
        clear_staged_files(stage)
        marker.unlink()
        stage.rmdir()


def install_version_files(root: Path, version: str) -> None:
    documents = {}
    modes = {}
    for filename in VERSION_FILES:
        path = root / filename
        mode = path.lstat().st_mode
        if not stat.S_ISREG(mode):
            msg = f"expected a regular file at {path}"
            raise ValueError(msg)
        modes[filename] = stat.S_IMODE(mode)
        # Keep the input line endings available to the style-preserving parser.
        contents = path.read_text(encoding="utf-8", newline="")
        documents[filename] = tomlkit.parse(contents)

    python_version = version.replace("-dev.", ".dev")
    workspace = table(documents["Cargo.toml"].get("workspace"), "Cargo.toml workspace")
    package = table(workspace.get("package"), "Cargo.toml workspace.package")
    set_field(package, version, "Cargo.toml workspace.package")
    project = table(
        documents["pyproject.toml"].get("project"), "pyproject.toml project"
    )
    if project.get("name") != "hoimin":
        msg = "expected the hoimin project in pyproject.toml"
        raise ValueError(msg)
    set_field(project, python_version, "pyproject.toml project")
    set_packages(documents["Cargo.lock"], CARGO_PACKAGES, version, "Cargo.lock")
    set_packages(documents["uv.lock"], {"hoimin"}, python_version, "uv.lock")

    with version_stage(root) as stage:
        for filename, document in documents.items():
            path = stage / filename
            contents = tomlkit.dumps(document)
            path.write_text(contents, encoding="utf-8", newline="\n")
            if path.read_bytes() != contents.encode("utf-8"):
                msg = f"incomplete staged version file: {filename}"
                raise OSError(msg)
            path.chmod(modes[filename])
        # Each replacement installs a complete file. A retry after a partial
        # installation reads the installed prefix and stamps all four again.
        for filename in VERSION_FILES:
            (stage / filename).replace(root / filename)


def update_version_files(root: Path, version: str) -> None:
    # A stable pathname outside the replaced files keeps concurrent callers
    # coordinated and lets the kernel release the lock on process exit.
    lock = FileLock(
        root / ".hoimin-release-version.lock", blocking=False, preserve_lock_file=True
    )
    try:
        acquisition = lock.acquire()
    except Timeout as error:
        msg = f"release version update already running in {root}"
        raise BlockingIOError(msg) from error
    with acquisition:
        install_version_files(root, version)
