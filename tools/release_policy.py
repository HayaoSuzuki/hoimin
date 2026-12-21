"""Supported release targets and version syntax, without tooling dependencies."""

import re
from collections.abc import Collection
from typing import NamedTuple

SEMVER = r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"


class ReleasePlatform(NamedTuple):
    name: str
    rust_target: str
    release_wheel_pattern: str
    published_wheel_tags: tuple[str, ...]


# The pattern identifies build candidates. Publication requires all listed
# platform tags exactly once on the same wheel, in any order.
RELEASE_PLATFORMS = (
    ReleasePlatform(
        "windows-x86_64", "x86_64-pc-windows-msvc", r"win_amd64", ("win_amd64",)
    ),
    ReleasePlatform(
        "linux-x86_64",
        "x86_64-unknown-linux-gnu",
        r"manylinux[^/]*x86_64",
        ("manylinux_2_17_x86_64", "manylinux2014_x86_64"),
    ),
    ReleasePlatform(
        "macos-aarch64",
        "aarch64-apple-darwin",
        r"macosx_[^/]*arm64",
        ("macosx_11_0_arm64",),
    ),
)
PLATFORM_NAMES = tuple(platform.name for platform in RELEASE_PLATFORMS)


def stable_wheel_version(tag: str) -> str:
    if re.fullmatch("v" + SEMVER, tag) is None:
        msg = f"expected stable vMAJOR.MINOR.PATCH tag, got {tag!r}"
        raise ValueError(msg)
    return tag[1:]


def matches_wheel_inventory(version: str, names: Collection[str]) -> bool:
    """Compare platform tags without changing names bound to signed artifacts."""
    prefix = f"hoimin-{version.replace('-dev.', '.dev')}-py3-none-"
    expected = {
        tuple(sorted(target.published_wheel_tags)) for target in RELEASE_PLATFORMS
    }
    for name in names:
        if not name.startswith(prefix) or not name.endswith(".whl"):
            return False
        tags = tuple(sorted(name[len(prefix) : -4].split(".")))
        if tags not in expected:
            return False
        expected.remove(tags)
    return not expected
