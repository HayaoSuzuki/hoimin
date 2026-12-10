"""Reserve release tags and prepare verified GitHub Release assets."""

from __future__ import annotations

import argparse
import hashlib
import importlib
import re
import shutil
import subprocess
import sys
import tarfile
import tomllib
import zipfile
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import TYPE_CHECKING, cast

import deal
from returns.result import Failure, Result, Success

if TYPE_CHECKING or bool(__package__):
    from .release_policy import PLATFORM_NAMES, RELEASE_PLATFORMS, SEMVER
else:
    from release_policy import PLATFORM_NAMES, RELEASE_PLATFORMS, SEMVER

ROOT = Path(__file__).resolve().parents[1]
PLATFORMS = PLATFORM_NAMES
TAG_ATTEMPTS = 5
RELEASE_STATE_REF = "refs/heads/hoimin-release-state"
VERSION_COMPONENT_COUNT = 3
EMPTY_SHA256 = hashlib.sha256(b"").hexdigest()

type VersionTuple = tuple[int, int, int]


def _stable_result_matches(
    version: str, *, result: Result[VersionTuple, ValueError]
) -> bool:
    parts = result.value_or(None)
    return parts is None or (
        len(parts) == VERSION_COMPONENT_COUNT
        and all(part >= 0 for part in parts)
        and ".".join(map(str, parts)) == version
    )


def _version_components(major: str, minor: str, patch: str) -> VersionTuple:
    return int(major), int(minor), int(patch)


@deal.ensure(_stable_result_matches)
def parse_stable_version(version: str) -> Result[VersionTuple, ValueError]:
    # returns uses Any for a variant's absent type parameter. These immutable
    # constructors carry only the concrete value/error below; narrow that slot
    # explicitly for ty without suppressing checks on the surrounding code.
    match = re.fullmatch(SEMVER, version)
    if match is None:
        msg = f"expected MAJOR.MINOR.PATCH, got {version!r}"
        return cast("Result[VersionTuple, ValueError]", Failure(ValueError(msg)))
    try:
        parts = _version_components(match[1], match[2], match[3])
    except ValueError as error:
        return cast("Result[VersionTuple, ValueError]", Failure(error))
    return cast("Result[VersionTuple, ValueError]", Success(parts))


def _release_result_matches(version: str, *, result: Result[None, ValueError]) -> bool:
    valid = re.fullmatch(SEMVER + r"(?:-dev\.(0|[1-9][0-9]*))?", version) is not None
    return isinstance(result, Success) == valid and result.value_or(None) is None


@deal.ensure(_release_result_matches)
def check_release_version(version: str) -> Result[None, ValueError]:
    if re.fullmatch(SEMVER + r"(?:-dev\.(0|[1-9][0-9]*))?", version) is None:
        msg = f"invalid release version: {version!r}"
        return cast("Result[None, ValueError]", Failure(ValueError(msg)))
    return cast("Result[None, ValueError]", Success(None))


def version_tuple(version: str) -> tuple[int, ...]:
    result = parse_stable_version(version)
    if isinstance(result, Failure):
        raise result.failure()
    return result.unwrap()


def validate_version(version: str) -> None:
    result = check_release_version(version)
    if isinstance(result, Failure):
        raise result.failure()


def git(root: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    # Only fixed git operations and validated release refs reach this boundary.
    return subprocess.run(  # noqa: S603
        ["git", "-C", str(root), *args],  # noqa: S607 -- Git is installed by CI.
        capture_output=True,
        text=True,
        check=check,
        timeout=120,
    )


def remote_release_state(root: Path) -> tuple[dict[str, str], str]:
    refs: dict[str, str] = {}
    for line in git(
        root, "ls-remote", "origin", "refs/tags/v*", RELEASE_STATE_REF
    ).stdout.splitlines():
        commit, ref = line.split()
        refs[ref] = commit
    tags = {}
    for ref, commit in refs.items():
        name = ref.removeprefix("refs/tags/")
        if re.fullmatch("v" + SEMVER, name):
            tags[name] = refs.get(ref + "^{}", commit)
    return tags, refs.get(RELEASE_STATE_REF, "")


def remote_tags(root: Path) -> dict[str, str]:
    return remote_release_state(root)[0]


def follows_commit(root: Path, commit: str, ancestor: str) -> bool:
    # Another run may have tagged a commit absent from this checkout. Fetch its
    # history before comparing; shallow boundaries cannot establish ancestry.
    if git(root, "rev-parse", "--is-shallow-repository").stdout.strip() == "true":
        git(root, "fetch", "--unshallow", "--no-tags", "origin")
    git(root, "fetch", "--no-tags", "origin", ancestor)
    result = git(root, "merge-base", "--is-ancestor", ancestor, commit, check=False)
    if result.returncode == 1:
        return False
    result.check_returncode()
    return True


def reserve_tag(root: Path, commit: str) -> str | None:
    if re.fullmatch(r"[0-9a-f]{40}", commit) is None:
        msg = "a full commit SHA is required"
        raise ValueError(msg)
    git(root, "cat-file", "-e", commit + "^{commit}")
    base = tomllib.loads((root / "Cargo.toml").read_text())["workspace"]["package"][
        "version"
    ]
    base_tuple = version_tuple(base)
    for _ in range(TAG_ATTEMPTS):
        tags, state = remote_release_state(root)
        existing = [tag for tag, sha in tags.items() if sha == commit]
        if existing:
            return max(existing, key=lambda tag: version_tuple(tag[1:]))
        ancestors = {state} if state else set()
        if tags:
            latest = max(tags, key=lambda tag: version_tuple(tag[1:]))
            ancestors.add(tags[latest])
        if any(not follows_commit(root, commit, ancestor) for ancestor in ancestors):
            return None
        versions = [version_tuple(tag[1:]) for tag in tags]
        next_version = base_tuple
        if versions:
            major, minor, patch = max(versions)
            next_version = max(base_tuple, (major, minor, patch + 1))
        tag = "v" + ".".join(map(str, next_version))
        # The state ref lease serializes writes to different commits, even
        # when version floors differ. Git can omit an already-current state
        # ref, so the workflow groups reservations of the same SHA. Atomic
        # push applies the sent updates together and version tags are immutable.
        pushed = git(
            root,
            "push",
            "--atomic",
            f"--force-with-lease={RELEASE_STATE_REF}:{state}",
            "origin",
            f"{commit}:refs/tags/{tag}",
            f"{commit}:{RELEASE_STATE_REF}",
            check=False,
        )
        if pushed.returncode == 0:
            return tag
        # Re-read remote state, including a successful push whose response was lost.
    tags = remote_tags(root)
    existing = [tag for tag, sha in tags.items() if sha == commit]
    if existing:
        return max(existing, key=lambda tag: version_tuple(tag[1:]))
    msg = "could not reserve a release tag after five attempts"
    raise RuntimeError(msg)


def set_version(root: Path, version: str) -> None:
    validate_version(version)
    python_version = version.replace("-dev.", ".dev")
    edits = (
        ("Cargo.toml", r'(\[workspace\.package\]\nversion = ")[^"]+("\n)', version),
        (
            "pyproject.toml",
            r'(\[project\]\nname = "hoimin"\nversion = ")[^"]+("\n)',
            python_version,
        ),
        (
            "Cargo.lock",
            r'(\[\[package\]\]\nname = "hoimin-cli"\nversion = ")[^"]+("\n)',
            version,
        ),
        (
            "Cargo.lock",
            r'(\[\[package\]\]\nname = "hoimin-budget-math"\nversion = ")[^"]+("\n)',
            version,
        ),
        (
            "Cargo.lock",
            r'(\[\[package\]\]\nname = "hoimin-core"\nversion = ")[^"]+("\n)',
            version,
        ),
        (
            "Cargo.lock",
            r'(\[\[package\]\]\nname = "hoimin-python"\nversion = ")[^"]+("\n)',
            version,
        ),
        (
            "uv.lock",
            r'(\[\[package\]\]\nname = "hoimin"\nversion = ")[^"]+("\n)',
            python_version,
        ),
    )
    updated: dict[str, str] = {}
    for name, pattern, replacement in edits:
        contents = updated.get(name, (root / name).read_text(encoding="utf-8"))
        contents, count = re.subn(
            pattern, lambda m, value=replacement: m[1] + value + m[2], contents
        )
        if count != 1:
            msg = f"expected exactly one package version in {name}"
            raise ValueError(msg)
        updated[name] = contents
    # Validate every edit before changing any file. No dependency resolution needed.
    for name, contents in updated.items():
        (root / name).write_text(contents, encoding="utf-8", newline="\n")


def package(
    root: Path, binary: Path, platform: str, version: str, directory: Path
) -> None:
    validate_version(version)
    if platform not in PLATFORMS:
        msg = f"unsupported platform: {platform}"
        raise ValueError(msg)
    if not binary.stat().st_size:
        msg = "empty executable"
        raise ValueError(msg)
    directory.mkdir(parents=True, exist_ok=True)
    prefix = f"hoimin-v{version}-{platform}"
    files = {
        "hoimin.exe" if platform.startswith("windows") else "hoimin": binary,
        "README.md": root / "README.md",
        "LICENSE": root / "LICENSE",
        "vendor/ruff_python_parser/LICENSE": root / "vendor/ruff_python_parser/LICENSE",
        "licenses/zstandard.txt": root / "licenses/zstandard.txt",
    }
    if platform.startswith("windows"):
        with zipfile.ZipFile(
            directory / (prefix + ".zip"), "w", zipfile.ZIP_DEFLATED
        ) as archive:
            for name, path in files.items():
                archive.write(path, name)
    else:
        with tarfile.open(directory / (prefix + ".tar.gz"), "w:gz") as archive:
            for name, path in files.items():
                info = archive.gettarinfo(path, arcname=name)
                if name == "hoimin":
                    info.mode = 0o755
                with path.open("rb") as stream:
                    archive.addfile(info, stream)


def checksums(
    directory: Path, version: str, commit: str = "", *, verify: bool = False
) -> bytes:
    validate_version(version)
    expected = {
        f"hoimin-v{version}-{platform}."
        + ("zip" if platform.startswith("windows") else "tar.gz")
        for platform in PLATFORMS
    }
    sbom = importlib.import_module("tools.sbom" if bool(__package__) else "sbom")
    expected.update(
        sbom.filename(version, platform, kind)
        for platform in PLATFORMS
        for kind in sbom.KINDS
    )
    wheels = {}
    python_version = re.escape(version.replace("-dev.", ".dev"))
    for target in RELEASE_PLATFORMS:
        platform = target.name
        wheel_platform = target.release_wheel_pattern
        pattern = rf"hoimin-{python_version}-[^-]+-[^-]+-{wheel_platform}\.whl"
        matches = [
            path.name
            for path in directory.iterdir()
            if re.fullmatch(pattern, path.name)
        ]
        if len(matches) != 1:
            msg = f"expected exactly one wheel for {platform}, got {matches}"
            raise ValueError(msg)
        expected.update(matches)
        wheels[platform] = matches[0]
    actual = {path.name for path in directory.iterdir()} - {"SHA256SUMS"}
    if actual != expected:
        msg = (
            f"unexpected release assets: missing={expected - actual}, "
            f"extra={actual - expected}"
        )
        raise ValueError(msg)
    lock_digests = set()
    approved = {}
    for platform in PLATFORMS:
        suffix = "zip" if platform.startswith("windows") else "tar.gz"
        for kind in sbom.KINDS:
            path = directory / sbom.filename(version, platform, kind)
            asset = directory / (
                wheels[platform]
                if kind == "wheel"
                else f"hoimin-v{version}-{platform}.{suffix}"
            )
            validated = sbom.validate(path, asset, platform, kind, version, commit)
            lock_digests.add(validated.lock_digest)
            approved[path.name] = validated.report_digest
            approved[asset.name] = validated.asset_digest
    if len(lock_digests) != 1:
        msg = "SBOMs describe different Cargo.lock files"
        raise ValueError(msg)
    observed = {name: hash_release_asset(directory / name) for name in sorted(approved)}
    for name, digest in observed.items():
        if digest != approved[name]:
            msg = f"release asset changed after validation: {name}"
            raise ValueError(msg)
    content = "".join(
        f"{digest}  {name}\n" for name, digest in observed.items()
    ).encode("utf-8")
    path = directory / "SHA256SUMS"
    if verify:
        verify_checksum_file(path, content)
    else:
        write_checksum_file(path, content)
    return content


def hash_release_asset(path: Path) -> str:
    if not path.is_file() or not path.stat().st_size:
        msg = f"empty or non-file release asset: {path.name}"
        raise ValueError(msg)
    with path.open("rb") as source:
        actual_digest = hashlib.file_digest(source, "sha256").hexdigest()
    if actual_digest == EMPTY_SHA256:
        msg = f"empty or non-file release asset: {path.name}"
        raise ValueError(msg)
    return actual_digest


def write_checksum_file(path: Path, content: bytes) -> None:
    with TemporaryDirectory(prefix=".checksums-", dir=path.parent) as staging:
        candidate = Path(staging) / path.name
        if candidate.write_bytes(content) != len(content):
            msg = "short write while staging SHA256SUMS"
            raise OSError(msg)
        candidate.replace(path)


def verify_checksum_file(path: Path, content: bytes) -> None:
    if not path.is_file() or path.read_bytes() != content:
        msg = "SHA256SUMS does not match the validated release assets"
        raise ValueError(msg)


def stage_wheel(source: Path, destination: Path) -> None:
    with TemporaryDirectory(prefix=".wheel-", dir=destination.parent) as staging:
        candidate = Path(staging) / destination.name
        shutil.copyfile(source, candidate)
        candidate.replace(destination)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT)
    commands = parser.add_subparsers(dest="command", required=True)
    tag = commands.add_parser("tag")
    tag.add_argument("--commit", required=True)
    version = commands.add_parser("set-version")
    version.add_argument("version")
    archive = commands.add_parser("package")
    archive.add_argument("--binary", type=Path, required=True)
    archive.add_argument("--platform", choices=PLATFORMS, required=True)
    archive.add_argument("--version", required=True)
    archive.add_argument("--directory", type=Path, required=True)
    sums = commands.add_parser("checksums")
    sums.add_argument("--directory", type=Path, required=True)
    sums.add_argument("--version", required=True)
    sums.add_argument("--commit", required=True)
    sums.add_argument("--verify", action="store_true", help="Verify without rewriting")
    sums.add_argument(
        "--print-manifest",
        action="store_true",
        help="Write verified manifest to stdout",
    )
    args = parser.parse_args()
    if args.command == "tag":
        tag = reserve_tag(args.root, args.commit)
        if tag is None:
            print(  # noqa: T201 -- Skip diagnostic; stdout stays empty.
                "Skipping release: commit does not follow the latest stable tag.",
                file=sys.stderr,
            )
        else:
            print(tag)  # noqa: T201 -- GitHub output.
    elif args.command == "set-version":
        set_version(args.root, args.version)
    elif args.command == "package":
        package(args.root, args.binary, args.platform, args.version, args.directory)
        for wheel in (args.root / "target/wheels").glob("*.whl"):
            stage_wheel(wheel, args.directory / wheel.name)
    else:
        if args.print_manifest and not args.verify:
            sums.error("--print-manifest requires --verify")
        content = checksums(
            args.directory, args.version, args.commit, verify=args.verify
        )
        if args.print_manifest:
            sys.stdout.buffer.write(content)


if __name__ == "__main__":
    main()
