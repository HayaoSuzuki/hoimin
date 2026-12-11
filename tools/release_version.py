"""Update the release version in the checkout's TOML manifests and lockfiles."""

from __future__ import annotations

import stat
from contextlib import ExitStack
from pathlib import Path
from typing import TYPE_CHECKING

import tomlkit
from tomlkit.container import OutOfOrderTableProxy
from tomlkit.items import InlineTable, Table

if TYPE_CHECKING or bool(__package__):
    from .cargo_lock_recovery import recover_cargo_lock
    from .directory_lock import directory_lock
    from .release_staging import owned_stage
else:
    from cargo_lock_recovery import recover_cargo_lock
    from directory_lock import directory_lock
    from release_staging import owned_stage

if TYPE_CHECKING:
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

    with owned_stage(
        root / VERSION_STAGE, VERSION_STAGE_MARKER, VERSION_FILES, purpose="version"
    ) as stage:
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
    with ExitStack() as lease:
        try:
            lease.enter_context(directory_lock(root, blocking=False))
        except BlockingIOError as error:
            msg = f"release version update already running in {root}"
            raise BlockingIOError(msg) from error
        recover_cargo_lock(root)
        install_version_files(root, version)
