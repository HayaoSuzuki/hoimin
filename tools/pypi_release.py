"""Validate published GitHub Release wheels before staging a PyPI upload."""

from __future__ import annotations

import argparse
import ctypes
import errno
import hashlib
import json
import os
import re
import shutil
import sys
import tomllib
import zipfile
from collections.abc import Generator
from contextlib import contextmanager
from email.parser import Parser
from pathlib import Path

from tools import pypi_staging
from tools.directory_lock import directory_lock
from tools.release_policy import RELEASE_PLATFORMS, SEMVER

ROOT = Path(__file__).resolve().parents[1]
PLATFORM_PATTERNS = tuple(
    re.escape(platform.published_wheel_tag) for platform in RELEASE_PLATFORMS
)
LICENSE_FILES = (
    "LICENSE",
    "vendor/ruff_python_parser/LICENSE",
    "licenses/zstandard.txt",
)
LINUX_AT_FDCWD = -100
LINUX_RENAME_NOREPLACE = 1
MACOS_RENAME_EXCL = 4


def _wheel_digest(wheel: Path) -> str:
    with wheel.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def validate_wheel(wheel: Path, version: str) -> None:
    project = tomllib.loads((ROOT / "pyproject.toml").read_text(encoding="utf-8"))[
        "project"
    ]
    prefix = f"hoimin-{version}.dist-info/"
    with zipfile.ZipFile(wheel) as archive:
        names = archive.namelist()
        metadata_files = [
            name for name in names if name.endswith(".dist-info/METADATA")
        ]
        if metadata_files != [prefix + "METADATA"] or len(names) != len(set(names)):
            msg = f"ambiguous wheel metadata: {wheel.name}"
            raise ValueError(msg)
        metadata = Parser().parsestr(archive.read(metadata_files[0]).decode("utf-8"))
        expected = {
            "Name": "hoimin",
            "Version": version,
            "Requires-Python": project["requires-python"],
            "License-Expression": "Elastic-2.0",
        }
        for field, value in expected.items():
            expected_value = value
            actual = metadata.get_all(field, [])
            if field == "Requires-Python":
                expected_value = ",".join(sorted(value.replace(" ", "").split(",")))
                actual = [
                    ",".join(sorted(item.replace(" ", "").split(",")))
                    for item in actual
                ]
            if actual != [expected_value]:
                msg = f"unexpected {field} in {wheel.name}"
                raise ValueError(msg)
        if set(metadata.get_all("License-File", [])) != set(LICENSE_FILES):
            msg = f"missing license declarations in {wheel.name}"
            raise ValueError(msg)
        for name in LICENSE_FILES:
            # Windows checkouts can package CRLF; compare text without rewriting wheels.
            actual_license = archive.read(prefix + "licenses/" + name).replace(
                b"\r\n", b"\n"
            )
            expected_license = (ROOT / name).read_bytes().replace(b"\r\n", b"\n")
            if actual_license != expected_license:
                msg = f"unexpected license text in {wheel.name}: {name}"
                raise ValueError(msg)


def _require_unused_output(output: Path) -> None:
    if os.path.lexists(output):
        raise FileExistsError(errno.EEXIST, os.strerror(errno.EEXIST), str(output))


def _install_new_directory(source: Path, output: Path) -> None:
    """Publish a complete directory without replacing even an empty destination."""
    if sys.platform == "win32":
        source.rename(output)
        return

    source_path, output_path = os.fsencode(source), os.fsencode(output)
    if b"\0" in source_path or b"\0" in output_path:
        msg = "embedded null byte in staging pathname"
        raise ValueError(msg)
    libc = ctypes.CDLL(None, use_errno=True)
    if sys.platform.startswith("linux") and hasattr(libc, "renameat2"):
        rename = libc.renameat2
        rename.argtypes = [
            ctypes.c_int,
            ctypes.c_char_p,
            ctypes.c_int,
            ctypes.c_char_p,
            ctypes.c_uint,
        ]
        rename.restype = ctypes.c_int
        result = rename(
            LINUX_AT_FDCWD,
            source_path,
            LINUX_AT_FDCWD,
            output_path,
            LINUX_RENAME_NOREPLACE,
        )
    elif sys.platform == "darwin":
        rename = libc.renamex_np
        rename.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
        rename.restype = ctypes.c_int
        result = rename(source_path, output_path, MACOS_RENAME_EXCL)
    else:
        msg = "exclusive directory rename is unavailable on this platform"
        raise OSError(errno.ENOTSUP, msg, str(output))
    if result != 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), str(output))


@contextmanager
def new_staging_output(output: Path) -> Generator[Path]:
    output.parent.mkdir(parents=True, exist_ok=True)
    stage = pypi_staging.stage_path(output)
    with directory_lock(output.parent):
        pypi_staging.discard_stage(stage)
        _require_unused_output(output)
        stage.mkdir(mode=0o700)
        try:
            (stage / pypi_staging.MARKER).touch(exist_ok=False)
            draft = stage / pypi_staging.DRAFT
            draft.mkdir()
            yield draft
            _install_new_directory(draft, output)
        finally:
            pypi_staging.discard_stage(stage)


def prepare_wheels(tag: str, release_json: Path, assets: Path, output: Path) -> None:
    if re.fullmatch("v" + SEMVER, tag) is None:
        msg = f"expected stable vMAJOR.MINOR.PATCH tag, got {tag!r}"
        raise ValueError(msg)
    state = json.loads(release_json.read_text())
    if (
        state.get("tagName") != tag
        or state.get("isDraft") is not False
        or state.get("isPrerelease") is not False
    ):
        msg = "expected a matching published, non-prerelease GitHub Release"
        raise ValueError(msg)
    version = tag[1:]
    wheels = sorted(assets.glob("*.whl"))
    if len(wheels) != len(PLATFORM_PATTERNS) or not all(
        sum(
            re.fullmatch(
                rf"hoimin-{re.escape(version)}-py3-none-{platform}\.whl", p.name
            )
            is not None
            for p in wheels
        )
        == 1
        for platform in PLATFORM_PATTERNS
    ):
        msg = "expected exactly one Windows, manylinux and macOS wheel for the tag"
        raise ValueError(msg)
    checksums: dict[str, str] = {}
    for line in (assets / "SHA256SUMS").read_text().splitlines():
        match = re.fullmatch(r"([0-9a-f]{64})  ([A-Za-z0-9_.-]+)", line)
        if match is None or match[2] in checksums:
            msg = "invalid or duplicate SHA256SUMS entry"
            raise ValueError(msg)
        checksums[match[2]] = match[1]
    if {name for name in checksums if name.endswith(".whl")} != {
        p.name for p in wheels
    }:
        msg = "SHA256SUMS wheel entries do not match the downloaded wheels"
        raise ValueError(msg)
    for wheel in wheels:
        if checksums[wheel.name] != _wheel_digest(wheel):
            msg = f"checksum mismatch: {wheel.name}"
            raise ValueError(msg)
        validate_wheel(wheel, version)
    # Stage nothing until every wheel passes; reject a reused output directory.
    with new_staging_output(output) as draft:
        for wheel in wheels:
            shutil.copyfile(wheel, draft / wheel.name)
        _verify_copied_wheels(
            draft, [wheel.name for wheel in wheels], checksums, version
        )


def _verify_copied_wheels(
    output: Path, names: list[str], approved: dict[str, str], version: str
) -> None:
    for name in names:
        copied = output / name
        if _wheel_digest(copied) != approved[name]:
            msg = f"staged wheel checksum mismatch: {name}"
            raise ValueError(msg)
        validate_wheel(copied, version)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tag", required=True)
    parser.add_argument("--release-json", type=Path, required=True)
    parser.add_argument("--assets", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    prepare_wheels(args.tag, args.release_json, args.assets, args.output)


if __name__ == "__main__":
    main()
