"""Reserve release tags and prepare verified GitHub Release assets."""

from __future__ import annotations

import argparse
import hashlib
import importlib
import os
import re
import shutil
import stat
import subprocess
import sys
import tomllib
from contextlib import contextmanager
from functools import partial
from pathlib import Path
from typing import TYPE_CHECKING, cast

import deal
from returns.result import Failure, Result, Success

if TYPE_CHECKING:
    from collections.abc import Generator

if TYPE_CHECKING or bool(__package__):
    from .release_archive import fingerprint_file, install_archive
    from .release_draft import verified_digests
    from .release_file import (
        NonRegularReleaseFileError,
        copy_release_file,
        digest_release_file,
        open_release_file,
    )
    from .release_policy import (
        PLATFORM_NAMES,
        RELEASE_PLATFORMS,
        SEMVER,
        ReleasePlatform,
        matches_wheel_inventory,
    )
    from .release_staging import (
        StageIdentity,
        artifact_directory_lock,
        claim_directory_stage,
        clear_staged_files,
        create_marked_draft,
        directory_stage_path,
        discard_directory_stage,
        draft_receipt,
        hold_leased_parent,
        install_new_directory,
        open_draft_child,
        open_draft_directory,
        owned_stage,
        remove_empty_directory,
        require_directory_identity,
        require_draft_receipt,
        require_unused_output,
        staging_entries,
    )
    from .release_version import update_version_files
else:
    from release_archive import fingerprint_file, install_archive
    from release_draft import verified_digests
    from release_file import (
        NonRegularReleaseFileError,
        copy_release_file,
        digest_release_file,
        open_release_file,
    )
    from release_policy import (
        PLATFORM_NAMES,
        RELEASE_PLATFORMS,
        SEMVER,
        ReleasePlatform,
        matches_wheel_inventory,
    )
    from release_staging import (
        StageIdentity,
        artifact_directory_lock,
        claim_directory_stage,
        clear_staged_files,
        create_marked_draft,
        directory_stage_path,
        discard_directory_stage,
        draft_receipt,
        hold_leased_parent,
        install_new_directory,
        open_draft_child,
        open_draft_directory,
        owned_stage,
        remove_empty_directory,
        require_directory_identity,
        require_draft_receipt,
        require_unused_output,
        staging_entries,
    )
    from release_version import update_version_files

ROOT = Path(__file__).resolve().parents[1]
PLATFORMS = PLATFORM_NAMES
TAG_ATTEMPTS = 5
RELEASE_STATE_REF = "refs/heads/hoimin-release-state"
VERSION_COMPONENT_COUNT = 3
EMPTY_SHA256 = hashlib.sha256(b"").hexdigest()
CHECKSUM_NAME = "SHA256SUMS"
CHECKSUM_STAGE = ".checksums-stage"
CHECKSUM_STAGE_MARKER = ".hoimin-sha256sums"
WHEEL_STAGE = ".release-wheel-stage"
WHEEL_STAGE_MARKER = ".hoimin-release-wheels"
WHEEL_DRAFT = "wheel.whl"
ASSEMBLY_STAGE_PREFIX = ".release-assembly-"
ASSEMBLY_STAGE_MARKER = ".hoimin-release-assembly"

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


def version_tuple(version: str) -> VersionTuple:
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


def reaches_shallow_boundary(root: Path, commit: str) -> bool:
    resolved = git(root, "rev-parse", "--path-format=absolute", "--git-path", "shallow")
    path = Path(resolved.stdout.strip())
    try:
        boundaries = set(path.read_text(encoding="ascii").splitlines())
    except FileNotFoundError:
        return False
    roots = git(root, "rev-list", "--max-parents=0", commit, "--").stdout.splitlines()
    return not boundaries.isdisjoint(roots)


def follows_commit(root: Path, commit: str, ancestor: str) -> bool:
    # Another run may have tagged a commit absent from this checkout. Fetch its
    # history before comparing, and deepen the checkout when possible.
    if git(root, "rev-parse", "--is-shallow-repository").stdout.strip() == "true":
        git(root, "fetch", "--unshallow", "--no-tags", "origin")
    git(root, "fetch", "--no-tags", "origin", ancestor)
    result = git(root, "merge-base", "--is-ancestor", ancestor, commit, check=False)
    if result.returncode == 1:
        if reaches_shallow_boundary(root, commit):
            msg = f"cannot verify release ancestry for {commit} with shallow history"
            raise RuntimeError(msg)
        return False
    result.check_returncode()
    return True


def next_release_tag(base: VersionTuple, latest: str | None) -> str:
    if latest is not None:
        major, minor, patch = version_tuple(latest[1:])
        base = max(base, (major, minor, patch + 1))
    return "v" + ".".join(map(str, base))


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
        latest = max(tags, key=lambda tag: version_tuple(tag[1:]), default=None)
        if latest is not None:
            ancestors.add(tags[latest])
        if any(not follows_commit(root, commit, ancestor) for ancestor in ancestors):
            return None
        if state and state not in tags.values():
            # A reader can see the state ref before its tag in an atomic push.
            # Another read is needed before using the tags to choose a version.
            continue
        tag = next_release_tag(base_tuple, latest)
        # The state ref lease serializes writes to different commits, even
        # when version floors differ. Git can omit an already-current state
        # ref, so the workflow groups reservations of the same SHA. Atomic
        # push applies the sent updates together and version tags are immutable.
        try:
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
        except subprocess.TimeoutExpired:
            # The remote may already have applied the push. The next read,
            # including the final lookup, can recover the installed tag.
            continue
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
    update_version_files(root, version)


def package(
    root: Path, binary: Path, platform: str, version: str, directory: Path
) -> None:
    output, files = standalone_package_inputs(
        root, binary, platform, version, directory
    )
    install_archive(output, files, windows=platform.startswith("windows"))


def standalone_package_inputs(
    root: Path, binary: Path, platform: str, version: str, directory: Path
) -> tuple[Path, dict[str, Path]]:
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
    suffix = ".zip" if platform.startswith("windows") else ".tar.gz"
    return directory / (prefix + suffix), files


def checksums(
    directory: Path, version: str, commit: str = "", *, verify: bool = False
) -> bytes:
    validate_version(version)
    with artifact_directory_lock(directory, purpose="checksum"):
        return checksums_under_lock(directory, version, commit, verify=verify)


def checksum_asset_names(directory: Path) -> set[str]:
    names = {path.name for path in directory.iterdir()} - {CHECKSUM_NAME}
    if CHECKSUM_STAGE in names:
        staging_entries(
            directory / CHECKSUM_STAGE,
            CHECKSUM_STAGE_MARKER,
            (CHECKSUM_NAME,),
            purpose="checksum",
        )
        names.remove(CHECKSUM_STAGE)
    return names


def release_package_names(
    version: str, target: ReleasePlatform, names: set[str]
) -> dict[str, str]:
    python_version = re.escape(version.replace("-dev.", ".dev"))
    pattern = (
        rf"hoimin-{python_version}-[^-]+-[^-]+-{target.release_wheel_pattern}\.whl"
    )
    wheels = sorted(name for name in names if re.fullmatch(pattern, name))
    if len(wheels) != 1:
        msg = f"expected exactly one wheel for {target.name}, got {wheels}"
        raise ValueError(msg)
    suffix = "zip" if target.name.startswith("windows") else "tar.gz"
    return {
        "standalone": f"hoimin-v{version}-{target.name}.{suffix}",
        "wheel": wheels[0],
    }


def publishable_digests(manifest: bytes, version: str) -> dict[str, str]:
    approved = verified_digests(manifest)
    wheels = {name for name in approved if name.endswith(".whl")}
    if not matches_wheel_inventory(version, wheels):
        msg = f"Unsupported PyPI wheel inventory for {version}: {sorted(wheels)}"
        raise ValueError(msg)
    return approved


def attestation_inputs(manifest: bytes, version: str) -> str:
    approved = publishable_digests(manifest, version)
    outputs = [
        "subject-checksums<<SUBJECTS\n",
        *(
            f"{digest.removeprefix('sha256:')}  {name}\n"
            for name, digest in approved.items()
        ),
        "SUBJECTS\n",
    ]
    names = set(approved)
    for target in RELEASE_PLATFORMS:
        wheel = release_package_names(version, target, names)["wheel"]
        outputs.append(f"{target.name}-name={wheel}\n")
        outputs.append(f"{target.name}-digest={approved[wheel]}\n")
    return "".join(outputs)


def discard_assembly_draft(
    draft: Path, identity: os.stat_result, parent_fd: int | None = None
) -> None:
    receipt = draft_receipt(identity)
    with artifact_directory_lock(
        draft, purpose="release assembly draft", parent_fd=parent_fd
    ) as lease:
        require_draft_receipt(
            draft, receipt, lease.identity, purpose="release assembly"
        )
        with open_draft_directory(
            draft, receipt, purpose="release assembly", parent_fd=parent_fd
        ) as fd:
            names: list[str] = []
            checksum_stage: os.stat_result | None = None
            with os.scandir(draft if fd is None else fd) as entries:
                for entry in entries:
                    path = draft / entry.name
                    info = (
                        path.lstat()
                        if fd is None
                        else entry.stat(follow_symlinks=False)
                    )
                    if entry.name == CHECKSUM_STAGE and stat.S_ISDIR(info.st_mode):
                        checksum_stage = info
                        continue
                    is_asset = entry.name.startswith("hoimin-") and entry.name.endswith(
                        (".whl", ".zip", ".tar.gz", ".cdx.json")
                    )
                    if not (
                        (is_asset or entry.name == CHECKSUM_NAME)
                        and stat.S_ISREG(info.st_mode)
                        and info.st_nlink == 1
                    ):
                        msg = f"unexpected release assembly staging entry at {path}"
                        raise ValueError(msg)
                    names.append(entry.name)
            if checksum_stage is not None:
                discard_legacy_checksum_stage(
                    draft / CHECKSUM_STAGE, checksum_stage, fd
                )
            clear_staged_files(draft, tuple(names), directory_fd=fd)
        remove_empty_directory(
            draft, identity, purpose="release assembly draft", parent_fd=parent_fd
        )


def discard_legacy_checksum_stage(
    stage: Path, inspected: os.stat_result, directory_fd: int | None
) -> None:
    if directory_fd is None:
        require_directory_identity(stage, inspected, purpose="checksum stage")
        with owned_stage(
            stage, CHECKSUM_STAGE_MARKER, (CHECKSUM_NAME,), purpose="checksum"
        ):
            pass
        return

    flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0)
    descriptor = os.open(stage.name, flags, dir_fd=directory_fd)
    try:
        if not os.path.samestat(os.fstat(descriptor), inspected):
            msg = f"checksum stage directory changed at {stage}"
            raise ValueError(msg)
        staging_entries(
            stage,
            CHECKSUM_STAGE_MARKER,
            (CHECKSUM_NAME,),
            purpose="checksum",
            directory_fd=descriptor,
        )
        clear_staged_files(
            stage, (CHECKSUM_NAME, CHECKSUM_STAGE_MARKER), directory_fd=descriptor
        )
        current = os.stat(stage.name, dir_fd=directory_fd, follow_symlinks=False)
        if not os.path.samestat(current, inspected):
            msg = f"checksum stage directory changed at {stage}"
            raise ValueError(msg)
        os.rmdir(stage.name, dir_fd=directory_fd)
    finally:
        os.close(descriptor)


def discard_assembly_stage(
    stage: Path, *, claim: StageIdentity | None = None, parent_fd: int | None = None
) -> None:
    discard_directory_stage(
        stage / ASSEMBLY_STAGE_MARKER,
        purpose="release assembly",
        discard_draft=discard_assembly_draft,
        claim=claim,
        parent_fd=parent_fd,
    )


@contextmanager
def release_assembly_draft(output: Path) -> Generator[tuple[Path, bytes]]:
    stage = directory_stage_path(output, ASSEMBLY_STAGE_PREFIX)
    with (
        artifact_directory_lock(output.parent, purpose="release assembly") as lease,
        hold_leased_parent(output.parent, lease),
    ):
        parent_fd = lease.descriptor
        discard_assembly_stage(stage, parent_fd=parent_fd)
        lease.require_current(output.parent)
        require_unused_output(output, parent_fd=parent_fd)
        claim = claim_directory_stage(
            stage, purpose="release assembly staging", parent_fd=parent_fd
        )
        try:
            lease.require_current(output.parent)
            draft, identity = create_marked_draft(
                stage,
                ASSEMBLY_STAGE_MARKER,
                claim.directory,
                purpose="release assembly",
                parent_fd=parent_fd,
            )
            claim = StageIdentity(claim.directory, identity)
            yield draft, draft_receipt(identity)
            lease.require_current(output.parent)
            install_new_directory(
                draft,
                output,
                expected_source=identity,
                expected_stage=claim.directory,
                parent_fd=parent_fd,
            )
            require_directory_identity(
                output,
                identity,
                purpose="published release assembly",
                directory_fd=parent_fd,
            )
            lease.require_current(output.parent)
        finally:
            discard_assembly_stage(stage, claim=claim, parent_fd=parent_fd)


def assemble_platform_artifacts(
    source: Path, output: Path, version: str, commit: str
) -> bytes:
    validate_version(version)
    sbom = importlib.import_module("tools.sbom" if bool(__package__) else "sbom")
    with release_assembly_draft(output) as (draft, receipt):
        for target in RELEASE_PLATFORMS:
            platform_dir = source / target.name
            entries = list(platform_dir.iterdir())
            actual = {entry.name for entry in entries}
            packages = release_package_names(version, target, actual)
            expected = set(packages.values()) | {
                sbom.filename(version, target.name, kind) for kind in sbom.KINDS
            }
            if actual != expected:
                msg = (
                    f"unexpected release assets for {target.name}: "
                    f"missing={expected - actual}, extra={actual - expected}"
                )
                raise ValueError(msg)
            for entry in entries:
                inspected = entry.lstat()
                if not stat.S_ISREG(inspected.st_mode):
                    msg = f"expected a regular release asset: {entry}"
                    raise ValueError(msg)
                with (
                    open_release_file(entry, inspected=inspected) as asset,
                    open_draft_child(
                        draft / entry.name, receipt, purpose="release assembly"
                    ) as out,
                ):
                    shutil.copyfileobj(asset, out)
        # Installation must succeed before the caller receives these exact bytes.
        return write_assembly_manifest(draft, receipt, version, commit)


def write_assembly_manifest(
    draft: Path, receipt: bytes, version: str, commit: str
) -> bytes:
    with artifact_directory_lock(draft, purpose="checksum"):
        with open_draft_directory(draft, receipt, purpose="release assembly") as fd:
            content = checksum_contents(draft, version, commit, directory_fd=fd)
        # PR previews exercise the signing policy before the assembly is installed.
        publishable_digests(content, version)
        # The entire assembly directory is already private until installation.
        with open_draft_child(
            draft / CHECKSUM_NAME, receipt, purpose="release assembly", mode="x+b"
        ) as manifest:
            if manifest.write(content) != len(content):
                msg = "short write while staging SHA256SUMS"
                raise OSError(msg)
            manifest.seek(0)
            if manifest.read(len(content) + 1) != content:
                msg = "staged SHA256SUMS differs from the validated manifest"
                raise OSError(msg)
        return content


def checksums_under_lock(
    directory: Path, version: str, commit: str, *, verify: bool
) -> bytes:
    content = checksum_contents(directory, version, commit)
    path = directory / CHECKSUM_NAME
    if verify:
        verify_checksum_file(path, content)
    else:
        write_checksum_file(path, content)
    return content


def checksum_contents(
    directory: Path, version: str, commit: str, *, directory_fd: int | None = None
) -> bytes:
    sbom = importlib.import_module("tools.sbom" if bool(__package__) else "sbom")
    validate_sbom = (
        sbom.validate
        if directory_fd is None
        else partial(sbom.validate, directory_fd=directory_fd)
    )
    hash_asset = (
        hash_release_asset
        if directory_fd is None
        else partial(hash_release_asset, directory_fd=directory_fd)
    )
    if directory_fd is None:
        names = {path.name for path in directory.iterdir()}
    else:
        with os.scandir(directory_fd) as entries:
            names = {entry.name for entry in entries}
    packages = {
        target.name: release_package_names(version, target, names)
        for target in RELEASE_PLATFORMS
    }
    expected = {name for files in packages.values() for name in files.values()}
    expected.update(
        sbom.filename(version, platform, kind)
        for platform in PLATFORMS
        for kind in sbom.KINDS
    )
    actual = (
        checksum_asset_names(directory)
        if directory_fd is None
        else names - {CHECKSUM_NAME}
    )
    if actual != expected:
        msg = (
            f"unexpected release assets: missing={expected - actual}, "
            f"extra={actual - expected}"
        )
        raise ValueError(msg)
    lock_digests = set()
    approved = {}
    for platform in PLATFORMS:
        for kind in sbom.KINDS:
            path = directory / sbom.filename(version, platform, kind)
            asset = directory / packages[platform][kind]
            validated = validate_sbom(path, asset, platform, kind, version, commit)
            lock_digests.add(validated.lock_digest)
            approved[path.name] = validated.report_digest
            approved[asset.name] = validated.asset_digest
    if len(lock_digests) != 1:
        msg = "SBOMs describe different Cargo.lock files"
        raise ValueError(msg)
    observed = {name: hash_asset(directory / name) for name in sorted(approved)}
    for name, digest in observed.items():
        if digest != approved[name]:
            msg = f"release asset changed after validation: {name}"
            raise ValueError(msg)
    return "".join(f"{digest}  {name}\n" for name, digest in observed.items()).encode(
        "utf-8"
    )


def hash_release_asset(path: Path, *, directory_fd: int | None = None) -> str:
    msg = f"empty or non-file release asset: {path.name}"
    if directory_fd is None and (not path.is_file() or not path.stat().st_size):
        raise ValueError(msg)
    try:
        actual_digest = (
            digest_release_file(path)
            if directory_fd is None
            else digest_release_file(path, directory_fd=directory_fd)
        )
    except NonRegularReleaseFileError as error:
        raise ValueError(msg) from error
    if actual_digest == EMPTY_SHA256:
        raise ValueError(msg)
    return actual_digest


def _checksum_file_matches(path: Path, content: bytes) -> bool:
    try:
        with open_release_file(path) as stream:
            # The extra byte distinguishes an exact file from an extended prefix.
            return stream.read(len(content) + 1) == content
    except IsADirectoryError, NonRegularReleaseFileError:
        return False


def write_checksum_file(path: Path, content: bytes) -> None:
    with owned_stage(
        path.parent / CHECKSUM_STAGE,
        CHECKSUM_STAGE_MARKER,
        (path.name,),
        purpose="checksum",
    ) as staging:
        candidate = staging / path.name
        if candidate.write_bytes(content) != len(content):
            msg = "short write while staging SHA256SUMS"
            raise OSError(msg)
        if not _checksum_file_matches(candidate, content):
            msg = "staged SHA256SUMS differs from the validated manifest"
            raise OSError(msg)
        candidate.replace(path)


def verify_checksum_file(path: Path, content: bytes) -> None:
    if not path.is_file() or not _checksum_file_matches(path, content):
        msg = "SHA256SUMS does not match the validated release assets"
        raise ValueError(msg)


def stage_wheel(source: Path, destination: Path, candidate: Path) -> None:
    if stat.S_ISFIFO(source.stat().st_mode):
        msg = f"wheel source is a named pipe: {source}"
        raise shutil.SpecialFileError(msg)
    expected = fingerprint_file(source)
    copy_release_file(source, candidate)
    if fingerprint_file(candidate) != expected:
        msg = f"wheel content changed during staging: {source.name}"
        raise ValueError(msg)
    candidate.replace(destination)


def stage_wheels(wheels: Path, directory: Path) -> None:
    with (
        artifact_directory_lock(directory, purpose="wheel staging"),
        owned_stage(
            directory / WHEEL_STAGE, WHEEL_STAGE_MARKER, (WHEEL_DRAFT,), purpose="wheel"
        ) as stage,
    ):
        candidate = stage / WHEEL_DRAFT
        for wheel in wheels.glob("*.whl"):
            stage_wheel(wheel, directory / wheel.name, candidate)


def manifest_sha256_argument(value: str) -> str:
    if re.fullmatch("[a-f0-9]{64}", value) is None:
        msg = "expected a full lowercase manifest SHA-256"
        raise argparse.ArgumentTypeError(msg)
    return value


def run_checksums_command(
    args: argparse.Namespace, parser: argparse.ArgumentParser
) -> None:
    expected = args.expected_manifest_sha256
    if args.print_manifest and not args.verify:
        parser.error("--print-manifest requires --verify")
    if args.print_attestation_inputs and not args.verify:
        parser.error("--print-attestation-inputs requires --verify")
    if expected is not None and not args.verify:
        parser.error("--expected-manifest-sha256 requires --verify")
    content = checksums(args.directory, args.version, args.commit, verify=args.verify)
    if expected is not None and hashlib.sha256(content).hexdigest() != expected:
        msg = "SHA256SUMS differs from the validation job's manifest"
        raise ValueError(msg)
    if args.print_manifest:
        sys.stdout.buffer.write(content)
    elif args.print_attestation_inputs:
        sys.stdout.write(attestation_inputs(content, args.version))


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
    assembly = commands.add_parser("assemble")
    assembly.add_argument("--platform-artifacts", type=Path, required=True)
    assembly.add_argument("--directory", type=Path, required=True)
    assembly.add_argument("--version", required=True)
    assembly.add_argument("--commit", required=True)
    assembly.add_argument(
        "--print-manifest-sha256",
        action="store_true",
        help="Write the assembled manifest's SHA-256 to stdout",
    )
    sums = commands.add_parser("checksums")
    sums.add_argument("--directory", type=Path, required=True)
    sums.add_argument("--version", required=True)
    sums.add_argument("--commit", required=True)
    sums.add_argument("--verify", action="store_true", help="Verify without rewriting")
    sums.add_argument("--expected-manifest-sha256", type=manifest_sha256_argument)
    output = sums.add_mutually_exclusive_group()
    output.add_argument(
        "--print-manifest",
        action="store_true",
        help="Write verified manifest to stdout",
    )
    output.add_argument(
        "--print-attestation-inputs",
        action="store_true",
        help="Write GitHub Actions outputs from the verified manifest",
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
        stage_wheels(args.root / "target/wheels", args.directory)
    elif args.command == "assemble":
        manifest = assemble_platform_artifacts(
            args.platform_artifacts, args.directory, args.version, args.commit
        )
        if args.print_manifest_sha256:
            sys.stdout.write(hashlib.sha256(manifest).hexdigest() + "\n")
    else:
        run_checksums_command(args, sums)


if __name__ == "__main__":
    main()
