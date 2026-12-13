from __future__ import annotations

import hashlib
import io
import json
import os
import shutil
import subprocess
import sys
import zipfile
from collections.abc import Callable
from contextlib import AbstractContextManager, ExitStack
from operator import delitem, setitem
from pathlib import Path
from typing import IO, TypedDict, override
from unittest.mock import patch

import pytest
import yaml

from tools import pypi_release, pypi_staging
from tools.release_staging import create_marked_draft

ROOT = Path(__file__).resolve().parents[1]
PLATFORMS = (
    "win_amd64",
    "manylinux_2_17_x86_64.manylinux2014_x86_64",
    "macosx_11_0_arm64",
)


def write_wheel(path: Path, *, license_expression: str = "Elastic-2.0") -> None:
    prefix = "hoimin-1.2.3.dist-info/"
    with zipfile.ZipFile(path, "w") as archive:
        archive.writestr(
            prefix + "METADATA",
            "Metadata-Version: 2.4\nName: hoimin\nVersion: 1.2.3\n"
            "Requires-Python: >=3.14,<3.16\n"
            f"License-Expression: {license_expression}\n"
            "License-File: LICENSE\n"
            "License-File: vendor/ruff_python_parser/LICENSE\n"
            "License-File: licenses/zstandard.txt\n\nDescription\n",
        )
        for name in pypi_release.LICENSE_FILES:
            archive.writestr(prefix + "licenses/" + name, (ROOT / name).read_bytes())


def write_checksums(assets: Path) -> None:
    (assets / "SHA256SUMS").write_text(
        "".join(
            f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.name}\n"
            for path in sorted(assets.glob("*.whl"))
        )
        + "0" * 64
        + "  hoimin-v1.2.3-linux-x86_64.tar.gz\n",
    )


@pytest.fixture
def release_assets(tmp_path: Path) -> Path:
    assets = tmp_path / "assets"
    assets.mkdir()
    for platform in PLATFORMS:
        write_wheel(assets / f"hoimin-1.2.3-py3-none-{platform}.whl")
    write_checksums(assets)
    (tmp_path / "release.json").write_text(
        json.dumps({"tagName": "v1.2.3", "isDraft": False, "isPrerelease": False})
    )
    return assets


def prepare(assets: Path, tag: str = "v1.2.3") -> subprocess.CompletedProcess[str]:
    return subprocess.run(  # noqa: S603
        [
            sys.executable,
            "-m",
            "tools.pypi_release",
            "--tag",
            tag,
            "--release-json",
            str(assets.parent / "release.json"),
            "--assets",
            str(assets),
            "--output",
            str(assets.parent / "dist"),
        ],
        cwd=ROOT,
        capture_output=True,
        text=True,
        check=False,
        timeout=30,
    )


def test_staging_entrypoint_runs_without_site_packages() -> None:
    result = subprocess.run(
        [sys.executable, "-S", "-m", "tools.pypi_release", "--help"],
        cwd=ROOT,
        capture_output=True,
        text=True,
        check=False,
        timeout=10,
    )

    assert result.returncode == 0, result.stderr


def test_stages_only_verified_wheels_without_changing_bytes(
    release_assets: Path,
) -> None:
    result = prepare(release_assets)

    assert result.returncode == 0, result.stderr
    staged = list((release_assets.parent / "dist").iterdir())

    assert {path.name for path in staged} == {
        f"hoimin-1.2.3-py3-none-{platform}.whl" for platform in PLATFORMS
    }
    assert {path.name: path.read_bytes() for path in staged} == {
        path.name: (release_assets / path.name).read_bytes() for path in staged
    }


class PublicationCase(TypedDict):
    cut: str
    published_after_exit: bool
    published_after_retry: bool
    retry_allowed: bool
    stage_after_exit: str
    stage_reclaimed: bool


def publication_cases() -> list[object]:
    path = ROOT / "formal/HoiminOracle/corpus/pypi-directory-publication.jsonl"
    rows = map(json.loads, path.read_text(encoding="utf-8").splitlines())
    return [pytest.param(row, id=row["id"]) for row in rows if "cut" in row]


@pytest.mark.parametrize("case", publication_cases())
def test_wheel_preparation_process_exit_matches_lean(
    release_assets: Path, case: PublicationCase
) -> None:
    inputs = set(release_assets.parent.iterdir())
    crashed = subprocess.run(  # noqa: S603 -- Run the local preparation code.
        [
            sys.executable,
            "-S",
            "-c",
            """\
import os
import shutil
import sys
from pathlib import Path
from unittest.mock import patch

from tools import pypi_release, pypi_staging, release_staging

assets = Path(sys.argv[1])
cut = sys.argv[2]
copy = shutil.copyfileobj
install = pypi_release._install_new_directory
open_child_file = release_staging._open_exclusive_child
discard = release_staging.clear_staged_files

def mark_or_exit(path, mode, directory_fd):
    if cut == "before-marker" and path.name == pypi_staging.MARKER and mode == "xb":
        os._exit(74)
    return open_child_file(path, mode, directory_fd)

def copy_or_exit(source, destination, length=0):
    if cut == "during-copy":
        destination.write(source.read(17))
        destination.flush()
        os._exit(74)
    copy(source, destination, length)

def install_or_exit(source, output, **options):
    if cut == "during-discard":
        message = "controlled failure before publication"
        raise OSError(message)
    if cut == "after-publish":
        install(source, output, **options)
    os._exit(74)

def discard_or_exit(path, names, **kwargs):
    if cut == "during-discard" and path.name == pypi_staging.DRAFT:
        discard(path, names[:1], **kwargs)
        os._exit(74)
    return discard(path, names, **kwargs)

with (
    patch.object(release_staging, "_open_exclusive_child", side_effect=mark_or_exit),
    patch.object(shutil, "copyfileobj", autospec=True, side_effect=copy_or_exit),
    patch.object(pypi_release, "_install_new_directory", side_effect=install_or_exit),
    patch.object(release_staging, "clear_staged_files", side_effect=discard_or_exit),
):
    pypi_release.prepare_wheels(
        "v1.2.3", assets.parent / "release.json", assets, assets.parent / "dist"
    )
""",
            str(release_assets),
            case["cut"],
        ],
        cwd=ROOT,
        capture_output=True,
        text=True,
        check=False,
        timeout=30,
    )
    assert crashed.returncode == 74, crashed.stderr
    output = release_assets.parent / "dist"

    assert output.is_dir() == case["published_after_exit"]
    stage = pypi_staging.stage_path(output)
    assert stage.is_dir()
    entries = {entry.name for entry in stage.iterdir()}
    if case["stage_after_exit"] == "empty":
        assert not entries
    else:
        recorded = (
            output
            if case["stage_after_exit"] == "marker"
            else stage / pypi_staging.DRAFT
        )
        identity = recorded.stat()
        assert (stage / pypi_staging.MARKER).read_bytes() == (
            f"{identity.st_dev}:{identity.st_ino}\n".encode("ascii")
        )
        if case["stage_after_exit"] == "marker":
            assert entries == {pypi_staging.MARKER}
        else:
            assert entries == {pypi_staging.MARKER, pypi_staging.DRAFT}
            assert list((stage / pypi_staging.DRAFT).glob("*.whl"))
    expected = {path.name: path.read_bytes() for path in release_assets.glob("*.whl")}
    if output.is_dir():
        assert {path.name: path.read_bytes() for path in output.iterdir()} == expected
    retried = prepare(release_assets)

    assert (retried.returncode == 0) == case["retry_allowed"], retried.stderr
    if not case["retry_allowed"]:
        assert "FileExistsError" in retried.stderr
    assert output.is_dir() == case["published_after_retry"]
    assert (not stage.exists()) == case["stage_reclaimed"]
    assert {path.name: path.read_bytes() for path in output.iterdir()} == expected
    assert set(release_assets.parent.iterdir()) == inputs | {output}


def test_publish_preserves_empty_directory_created_during_copy(tmp_path: Path) -> None:
    output = tmp_path / "release"
    approved = {"wheel.whl": hashlib.sha256(b"verified bundle").hexdigest()}
    with ExitStack() as stack:
        draft, _receipt = stack.enter_context(
            pypi_release.new_staging_output(output, approved=approved)
        )
        (draft / "wheel.whl").write_bytes(b"verified bundle")
        output.mkdir()
        original = output.stat().st_ino
        with pytest.raises(FileExistsError):
            stack.close()

    assert output.stat().st_ino == original
    assert not list(output.iterdir())
    assert set(tmp_path.iterdir()) == {output}


class IdentityCase(TypedDict):
    schema: int
    id: str
    timing: str
    linked: bool
    expected: dict[str, bool]


class BoundaryCase(TypedDict):
    id: str
    expected: dict[str, bool]


def directory_boundary_cases(boundary: str) -> list[object]:
    path = ROOT / "formal/HoiminOracle/corpus/pypi-directory-publication.jsonl"
    rows = map(json.loads, path.read_text(encoding="utf-8").splitlines())
    return [
        pytest.param(row, id=row["id"])
        for row in rows
        if row.get("boundary") == boundary
    ]


def identity_cases() -> list[object]:
    path = ROOT / "formal/HoiminOracle/corpus/pypi-directory-publication.jsonl"
    rows = map(json.loads, path.read_text(encoding="utf-8").splitlines())
    return [pytest.param(row, id=row["id"]) for row in rows if "timing" in row]


@pytest.mark.parametrize("case", identity_cases())
def test_prepare_replaced_directory_matches_lean(
    release_assets: Path,
    monkeypatch: pytest.MonkeyPatch,
    case: IdentityCase,
) -> None:
    assert case["schema"] == 1
    timing, linked = case["timing"], case["linked"]
    if linked and sys.platform == "win32":
        pytest.skip("directory symlinks require a Windows privilege")
    root = release_assets.parent
    output = root / "dist"
    stage = pypi_staging.stage_path(output)
    saved = root / "original"
    peer = root / "peer"
    install = pypi_release._install_new_directory  # noqa: SLF001 -- Inject at publication.
    arguments = ("v1.2.3", root / "release.json", release_assets, output)
    contents = {
        wheel.name: wheel.read_bytes() for wheel in release_assets.glob("*.whl")
    }

    def replace(path: Path) -> None:
        path.rename(saved)
        shutil.copytree(saved, peer if linked else path)
        if linked:
            path.symlink_to(peer, target_is_directory=True)

    def install_with_replacement(
        source: Path,
        target: Path,
        *,
        expected_source: os.stat_result,
        expected_stage: os.stat_result,
        parent_fd: int | None,
    ) -> None:
        if timing == "before_rename":
            replace(source)
        install(
            source,
            target,
            expected_source=expected_source,
            expected_stage=expected_stage,
            parent_fd=parent_fd,
        )
        if timing == "after_rename":
            replace(target)

    with monkeypatch.context() as patcher:
        patcher.setattr(
            pypi_release, "_install_new_directory", install_with_replacement
        )
        assert not case["expected"]["accepted"]
        with pytest.raises(ValueError, match="directory"):
            pypi_release.prepare_wheels(*arguments)

    occupied, retained = os.path.lexists(output), stage.is_dir()
    assert occupied is case["expected"]["occupied"]
    assert retained is case["expected"]["stage_retained"]

    replacement = stage / pypi_staging.DRAFT if retained else output
    original_replacement = replacement.lstat()
    with pytest.raises((ValueError, FileExistsError)):
        pypi_release.prepare_wheels(*arguments)
    assert case["expected"]["retry_needs_repair"]
    assert os.path.samestat(replacement.lstat(), original_replacement)
    assert {
        wheel.name: wheel.read_bytes() for wheel in replacement.iterdir()
    } == contents
    assert {wheel.name: wheel.read_bytes() for wheel in saved.iterdir()} == contents
    if linked:
        replacement.unlink()
        assert {wheel.name: wheel.read_bytes() for wheel in peer.iterdir()} == contents
    else:
        replacement.rename(peer)
    pypi_release.prepare_wheels(*arguments)
    assert not stage.exists()
    assert {wheel.name: wheel.read_bytes() for wheel in output.iterdir()} == contents


def test_prepare_recovers_legacy_empty_marker(release_assets: Path) -> None:
    root = release_assets.parent
    output = root / "dist"
    stage = pypi_staging.stage_path(output)
    draft = stage / pypi_staging.DRAFT
    draft.mkdir(parents=True)
    (stage / pypi_staging.MARKER).touch()
    (draft / next(release_assets.glob("*.whl")).name).write_bytes(b"interrupted copy")

    pypi_release.prepare_wheels("v1.2.3", root / "release.json", release_assets, output)

    assert not stage.exists()
    assert {wheel.name: wheel.read_bytes() for wheel in output.iterdir()} == {
        wheel.name: wheel.read_bytes() for wheel in release_assets.glob("*.whl")
    }


@pytest.mark.skipif(sys.platform == "win32", reason="uses POSIX rename semantics")
@pytest.mark.parametrize("case", directory_boundary_cases("copy_parent"))
def test_prepare_does_not_copy_into_replacement_parent(
    release_assets: Path, case: BoundaryCase
) -> None:
    root = release_assets.parent
    output = root / "dist"
    draft = pypi_staging.stage_path(output) / pypi_staging.DRAFT
    original = root / "original"
    peer = root / "peer"
    peer.mkdir()
    open_file = os.open
    replaced = False

    def open_child(
        name: str | bytes | os.PathLike[str] | os.PathLike[bytes],
        flags: int,
        mode: int = 0o777,
        *,
        dir_fd: int | None = None,
    ) -> int:
        nonlocal replaced
        if (
            dir_fd is not None
            and flags & os.O_EXCL
            and os.fsdecode(name).endswith(".whl")
            and not replaced
        ):
            draft.rename(original)
            draft.symlink_to(peer, target_is_directory=True)
            replaced = True
        return open_file(name, flags, mode, dir_fd=dir_fd)

    with (
        patch.object(os, "open", side_effect=open_child),
        pytest.raises((ValueError, OSError), match="directory"),
    ):
        pypi_release.prepare_wheels(
            "v1.2.3", root / "release.json", release_assets, output
        )

    assert replaced
    assert draft.is_symlink()
    assert draft.samefile(peer)
    assert not os.path.lexists(output)
    assert bool(list(peer.iterdir())) is case["expected"]["peer_written"]
    assert bool(list(original.iterdir())) is case["expected"]["original_written"]


def replace_copy_draft(output: Path, *, replace_stage: bool) -> Path:
    stage = pypi_staging.stage_path(output)
    marker = stage / pypi_staging.MARKER
    original = output.parent / "original-draft"
    if replace_stage:
        stage.rename(original)
        stage.mkdir()
    else:
        (stage / pypi_staging.DRAFT).rename(original)
        marker.unlink()
    create_marked_draft(stage, marker.name, stage.stat(), purpose="PyPI")
    return original


@pytest.mark.skipif(os.name != "posix", reason="POSIX permits moving an open directory")
@pytest.mark.parametrize("case", directory_boundary_cases("copy_receipt"))
def test_prepare_refuses_another_draft_with_its_own_receipt(
    release_assets: Path, monkeypatch: pytest.MonkeyPatch, case: BoundaryCase
) -> None:
    root = release_assets.parent
    output = root / "dist"
    stage = pypi_staging.stage_path(output)
    draft = stage / pypi_staging.DRAFT
    original: Path | None = None
    copy = pypi_release.copy_draft_file

    def copy_after_replacement(
        source: Path, destination: Path, *, receipt: bytes
    ) -> None:
        nonlocal original
        if original is None:
            original = replace_copy_draft(
                output, replace_stage=case["id"] == "replace_marked_stage"
            )
        copy(source, destination, receipt=receipt)

    monkeypatch.setattr(pypi_release, "copy_draft_file", copy_after_replacement)
    with pytest.raises(ValueError, match="directory changed"):
        pypi_release.prepare_wheels(
            "v1.2.3", root / "release.json", release_assets, output
        )

    assert original is not None
    assert original.is_dir()
    assert not output.exists()
    assert draft.is_dir() is case["expected"]["replacement_retained"]
    assert any(draft.iterdir()) is case["expected"]["replacement_written"]


@pytest.mark.parametrize("case", directory_boundary_cases("publish_wheel"))
def test_prepare_rechecks_published_wheel_bytes(
    release_assets: Path, monkeypatch: pytest.MonkeyPatch, case: BoundaryCase
) -> None:
    root = release_assets.parent
    output = root / "dist"
    install = pypi_release._install_new_directory  # noqa: SLF001 -- Inject after draft verification.
    changed: list[str] = []

    def install_changed(
        source: Path,
        target: Path,
        *,
        expected_source: os.stat_result,
        expected_stage: os.stat_result,
        parent_fd: int | None,
    ) -> None:
        wheel = min(source.glob("*.whl"))
        data = wheel.read_bytes()
        wheel.write_bytes(bytes([data[0] ^ 1]) + data[1:])
        changed.append(wheel.name)
        install(
            source,
            target,
            expected_source=expected_source,
            expected_stage=expected_stage,
            parent_fd=parent_fd,
        )

    monkeypatch.setattr(pypi_release, "_install_new_directory", install_changed)
    assert not case["expected"]["accepted"]
    with pytest.raises(ValueError, match="published PyPI checksum"):
        pypi_release.prepare_wheels(
            "v1.2.3", root / "release.json", release_assets, output
        )

    (name,) = changed
    assert output.exists() is case["expected"]["occupied"]
    assert (output / name).read_bytes() != (release_assets / name).read_bytes()
    assert not pypi_staging.stage_path(output).exists()


@pytest.mark.skipif(sys.platform == "win32", reason="uses POSIX concurrent writes")
@pytest.mark.parametrize("case", directory_boundary_cases("publication_version"))
def test_prepare_rejects_changes_during_public_readback(
    release_assets: Path, monkeypatch: pytest.MonkeyPatch, case: BoundaryCase
) -> None:
    fault = case["id"]
    root = release_assets.parent
    output = root / "dist"
    first = output / min(release_assets.glob("*.whl")).name
    hash_stream = hashlib.file_digest
    changes: list[Path] = []

    def change_file(path: Path) -> None:
        old = path.stat()
        data = path.read_bytes()
        if fault == "replace_inode":
            replacement = root / "replacement.whl"
            replacement.write_bytes(data)
            replacement.chmod(old.st_mode)
            os.utime(replacement, ns=(old.st_atime_ns, old.st_mtime_ns))
            replacement.replace(path)
        else:
            path.write_bytes(bytes([data[0] ^ 1]) + data[1:])
            os.utime(path, ns=(old.st_atime_ns, old.st_mtime_ns))
        changes.append(path)

    def hash_then_change(stream: io.BufferedReader, digest: str):  # noqa: ANN202 -- Retain the actual hash object.
        observed = hash_stream(stream, digest)
        path = Path(stream.name)
        if (
            path.parent == output
            and not changes
            and ((path == first) == (fault == "during_hash"))
        ):
            change_file(first)
        return observed

    monkeypatch.setattr(hashlib, "file_digest", hash_then_change)
    assert not case["expected"]["accepted"]
    with pytest.raises(ValueError, match="published PyPI file changed"):
        pypi_release.prepare_wheels(
            "v1.2.3", root / "release.json", release_assets, output
        )

    assert changes == [first]
    assert output.is_dir() is case["expected"]["occupied"]
    assert not pypi_staging.stage_path(output).exists()


@pytest.mark.skipif(os.name != "posix", reason="POSIX permits moving an open directory")
@pytest.mark.parametrize("case", directory_boundary_cases("publication_directory"))
def test_published_readback_uses_the_installed_directory(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, case: BoundaryCase
) -> None:
    output = tmp_path / "dist"
    original = tmp_path / "original"
    alternate = tmp_path / "alternate"
    name = "wheel.whl"
    approved_bytes = b"approved wheel"
    corrupt_bytes = b"different installed wheel"
    approved = {name: hashlib.sha256(approved_bytes).hexdigest()}
    verify = pypi_staging.verify_published_files
    inventory = pypi_staging._draft_entry_stats  # noqa: SLF001 -- Move the directory immediately before inventory.

    def replace_output() -> None:
        (output / name).write_bytes(corrupt_bytes)
        output.rename(original)
        output.mkdir()
        (output / name).write_bytes(approved_bytes)

    def inventory_at_cut(
        path: Path, *, directory_fd: int | None = None
    ) -> dict[str, os.stat_result]:
        if (
            case["id"] == "replaced_before_inventory"
            and path == output
            and not original.exists()
        ):
            replace_output()
        return inventory(path, directory_fd=directory_fd)

    def verify_at_cut(
        path: Path,
        digests: dict[str, str],
        *,
        identity: os.stat_result,
        parent_fd: int | None = None,
    ) -> None:
        if case["id"] == "replaced_before_directory_open":
            replace_output()
        try:
            verify(path, digests, identity=identity, parent_fd=parent_fd)
        finally:
            if original.exists():
                output.rename(alternate)
                original.rename(output)

    monkeypatch.setattr(pypi_staging, "_draft_entry_stats", inventory_at_cut)
    monkeypatch.setattr(pypi_staging, "verify_published_files", verify_at_cut)
    assert not case["expected"]["accepted"]
    with (
        pytest.raises(ValueError, match="published PyPI"),
        pypi_release.new_staging_output(output, approved=approved) as (draft, receipt),
        pypi_staging.open_draft_file(draft / name, receipt) as target,
    ):
        target.write(approved_bytes)

    assert output.is_dir() is case["expected"]["occupied"]
    assert (output / name).read_bytes() == corrupt_bytes
    assert (alternate / name).read_bytes() == approved_bytes


@pytest.mark.skipif(sys.platform != "win32", reason="uses Windows directory sharing")
def test_windows_draft_parent_cannot_be_renamed_during_write(tmp_path: Path) -> None:
    output = tmp_path / "dist"
    approved = {"wheel.whl": hashlib.sha256(b"wheel").hexdigest()}
    with (
        pypi_release.new_staging_output(output, approved=approved) as (draft, receipt),
        pypi_staging.open_draft_file(draft / "wheel.whl", receipt) as target,
    ):
        with pytest.raises(PermissionError):
            draft.rename(tmp_path / "moved")
        target.write(b"wheel")
    assert (output / "wheel.whl").read_bytes() == b"wheel"


@pytest.mark.skipif(sys.platform != "win32", reason="uses Windows file sharing")
def test_windows_public_readback_keeps_verified_file_protected(
    release_assets: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    root = release_assets.parent
    output = root / "dist"
    first = output / min(release_assets.glob("*.whl")).name
    hash_stream = hashlib.file_digest
    blocked: list[Path] = []

    def hash_then_try_write(stream: io.BufferedReader, digest: str):  # noqa: ANN202 -- Retain the actual hash object.
        observed = hash_stream(stream, digest)
        path = Path(stream.name)
        if path.parent == output and path != first and not blocked:
            with pytest.raises(PermissionError):
                first.write_bytes(b"replacement")
            blocked.append(first)
        return observed

    monkeypatch.setattr(hashlib, "file_digest", hash_then_try_write)
    pypi_release.prepare_wheels("v1.2.3", root / "release.json", release_assets, output)
    assert blocked == [first]
    assert first.read_bytes() == (release_assets / first.name).read_bytes()


@pytest.mark.parametrize("marked", [False, True], ids=["unmarked", "unknown-entry"])
def test_staging_preserves_unrecognized_directory_contents(
    tmp_path: Path, *, marked: bool
) -> None:
    output = tmp_path / "release"
    stage = pypi_staging.stage_path(output)
    stage.mkdir()
    if marked:
        (stage / pypi_staging.MARKER).touch()
        draft = stage / pypi_staging.DRAFT
        draft.mkdir()
    else:
        draft = stage
    unrelated = draft / "notes.txt"
    unrelated.write_bytes(b"preserve this")

    with (
        pytest.raises(ValueError, match="unexpected"),
        pypi_release.new_staging_output(output, approved={}),
    ):
        pytest.fail("an unrecognized staging directory was used")

    assert unrelated.read_bytes() == b"preserve this"
    assert not output.exists()


@pytest.mark.skipif(sys.platform == "win32", reason="uses a POSIX flock probe")
def test_active_stage_holds_the_parent_lock(release_assets: Path) -> None:
    output = release_assets.parent / "dist"
    approved = {"wheel.whl": hashlib.sha256(b"verified bundle").hexdigest()}
    with pypi_release.new_staging_output(output, approved=approved) as (
        draft,
        _receipt,
    ):
        contender = subprocess.run(  # noqa: S603 -- Probe the same local parent directory.
            [
                sys.executable,
                "-S",
                "-c",
                """\
import fcntl
import os
import sys

parent = os.open(sys.argv[1], os.O_RDONLY)
try:
    try:
        fcntl.flock(parent, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        sys.exit(74)
finally:
    os.close(parent)
""",
                str(output.parent),
            ],
            cwd=ROOT,
            capture_output=True,
            text=True,
            check=False,
            timeout=10,
        )
        assert contender.returncode == 74, contender.stderr
        (draft / "wheel.whl").write_bytes(b"verified bundle")

    assert (output / "wheel.whl").read_bytes() == b"verified bundle"


def test_staging_creates_missing_intermediate_output_directories(
    release_assets: Path,
) -> None:
    output = release_assets.parent / "new-parent" / "nested" / "dist"
    source_wheel = release_assets / "hoimin-1.2.3-py3-none-win_amd64.whl"
    expected_bytes = source_wheel.read_bytes()

    pypi_release.prepare_wheels(
        "v1.2.3", release_assets.parent / "release.json", release_assets, output
    )

    assert output.is_dir()
    assert (output / source_wheel.name).read_bytes() == expected_bytes


@pytest.mark.parametrize("requires_python", [">=3.14, <3.16", "<3.16,>=3.14"])
def test_accepts_equivalent_python_specifier_formatting(
    release_assets: Path, requires_python: str
) -> None:
    wheel = release_assets / "hoimin-1.2.3-py3-none-win_amd64.whl"
    with zipfile.ZipFile(wheel) as archive:
        files = {name: archive.read(name) for name in archive.namelist()}
    metadata = "hoimin-1.2.3.dist-info/METADATA"
    files[metadata] = files[metadata].replace(b">=3.14,<3.16", requires_python.encode())
    with zipfile.ZipFile(wheel, "w") as archive:
        for name, content in files.items():
            archive.writestr(name, content)
    write_checksums(release_assets)
    result = prepare(release_assets)

    assert result.returncode == 0, result.stderr


@pytest.mark.parametrize("line_ending", [b"\n", b"\r\n"], ids=["LF", "CRLF"])
def test_accepts_license_line_endings_without_changing_wheel_bytes(
    release_assets: Path, line_ending: bytes
) -> None:
    wheel = release_assets / "hoimin-1.2.3-py3-none-win_amd64.whl"
    with zipfile.ZipFile(wheel) as archive:
        files = {name: archive.read(name) for name in archive.namelist()}
    for name in pypi_release.LICENSE_FILES:
        member = "hoimin-1.2.3.dist-info/licenses/" + name
        files[member] = (
            files[member].replace(b"\r\n", b"\n").replace(b"\n", line_ending)
        )
    with zipfile.ZipFile(wheel, "w") as archive:
        for name, content in files.items():
            archive.writestr(name, content)
    write_checksums(release_assets)
    original = wheel.read_bytes()
    result = prepare(release_assets)

    assert result.returncode == 0, result.stderr
    assert (release_assets.parent / "dist" / wheel.name).read_bytes() == original


@pytest.mark.parametrize("license_name", pypi_release.LICENSE_FILES)
@pytest.mark.parametrize(
    ("old", "new"),
    [(b"License", b"Modified"), (b" ", b"  ")],
    ids=["text", "whitespace"],
)
def test_rejects_license_changes_with_windows_line_endings(
    release_assets: Path, license_name: str, old: bytes, new: bytes
) -> None:
    wheel = release_assets / "hoimin-1.2.3-py3-none-win_amd64.whl"
    with zipfile.ZipFile(wheel) as archive:
        files = {name: archive.read(name) for name in archive.namelist()}
    member = "hoimin-1.2.3.dist-info/licenses/" + license_name
    content = files[member].replace(b"\r\n", b"\n").replace(b"\n", b"\r\n")
    files[member] = content.replace(old, new, 1)
    with zipfile.ZipFile(wheel, "w") as archive:
        for name, content in files.items():
            archive.writestr(name, content)
    write_checksums(release_assets)
    result = prepare(release_assets)

    assert result.returncode != 0
    assert "unexpected license text" in result.stderr
    assert not (release_assets.parent / "dist").exists()


def add_extra_wheel(assets: Path) -> None:
    write_wheel(assets / "hoimin-1.2.3-py3-none-any.whl")
    write_checksums(assets)


@pytest.mark.parametrize(
    "damage_assets",
    [
        pytest.param(
            lambda assets: (assets / "hoimin-1.2.3-py3-none-win_amd64.whl").unlink(),
            id="missing-platform",
        ),
        pytest.param(add_extra_wheel, id="extra-wheel"),
        pytest.param(
            lambda assets: (assets / "hoimin-1.2.3-py3-none-win_amd64.whl").write_bytes(
                b"corrupted"
            ),
            id="corrupt-wheel",
        ),
        pytest.param(
            lambda assets: (assets / "SHA256SUMS").write_text(""), id="missing-checksum"
        ),
        pytest.param(
            lambda assets: (assets / "SHA256SUMS").write_text(
                (assets / "SHA256SUMS").read_text() * 2
            ),
            id="duplicate-checksum",
        ),
    ],
)
def test_rejects_bad_assets_before_staging(
    release_assets: Path, damage_assets: Callable[[Path], object]
) -> None:
    damage_assets(release_assets)

    result = prepare(release_assets)

    assert result.returncode != 0
    assert not (release_assets.parent / "dist").exists()


@pytest.mark.parametrize("fault", ["none", "format", "utf8", "digest"])
def test_prepare_reads_manifest_in_chunks_without_changing_error_precedence(
    release_assets: Path, monkeypatch: pytest.MonkeyPatch, fault: str
) -> None:
    manifest = release_assets / "SHA256SUMS"
    limit = 64 * 1024
    wire = b"0" * 64 + b"  " + b"a" * (limit - 67) + b"\r\n" + manifest.read_bytes()
    if fault != "none":
        wire = b"malformed row\n" + wire
    if fault in {"utf8", "digest"}:
        wire += b"\xff"

    expected = hashlib.sha256(wire).hexdigest() if fault != "digest" else "0" * 64
    read_sizes: list[int] = []

    class BoundedManifest(io.BytesIO):
        @override
        def read(self, size: int | None = -1, /) -> bytes:
            assert size is not None
            assert 0 < size <= limit
            data = super().read(size)
            read_sizes.append(len(data))
            return data

    original_open = pypi_release.open_release_file

    def open_asset(path: Path) -> AbstractContextManager[IO[bytes]]:
        if path == manifest:
            return BoundedManifest(wire)
        return original_open(path)

    monkeypatch.setattr(pypi_release, "open_release_file", open_asset)
    stage = release_assets.parent / "dist"
    arguments = (
        "v1.2.3",
        release_assets.parent / "release.json",
        release_assets,
        stage,
    )
    if fault == "none":
        approved = pypi_release.prepare_wheels(
            *arguments, expected_manifest_sha256=expected
        )
        assert set(approved) == {path.name for path in stage.iterdir()}
    else:
        error, message = {
            "format": (ValueError, "invalid or duplicate SHA256SUMS entry"),
            "utf8": (UnicodeDecodeError, "invalid start byte"),
            "digest": (ValueError, "differs from the published release manifest"),
        }[fault]
        with pytest.raises(error, match=message):
            pypi_release.prepare_wheels(*arguments, expected_manifest_sha256=expected)
        assert not stage.exists()
    assert sum(read_sizes) == len(wire)
    assert read_sizes[-1] == 0


WHEEL_METADATA = "hoimin-1.2.3.dist-info/METADATA"
WHEEL_LICENSE = "hoimin-1.2.3.dist-info/licenses/LICENSE"


@pytest.mark.parametrize(
    "corrupt",
    [
        pytest.param(
            lambda files: setitem(
                files,
                WHEEL_METADATA,
                files[WHEEL_METADATA].replace(b"Elastic-2.0", b"MIT"),
            ),
            id="old-license",
        ),
        pytest.param(
            lambda files: setitem(
                files,
                WHEEL_METADATA,
                files[WHEEL_METADATA].replace(b"Version: 1.2.3", b"Version: 1.2.4"),
            ),
            id="wrong-version",
        ),
        pytest.param(lambda files: delitem(files, WHEEL_LICENSE), id="missing-license"),
        pytest.param(
            lambda files: setitem(
                files,
                WHEEL_METADATA,
                files[WHEEL_METADATA].replace(b"License-File: LICENSE\n", b""),
            ),
            id="missing-license-declaration",
        ),
        pytest.param(
            lambda files: setitem(files, WHEEL_LICENSE, b"different terms"),
            id="wrong-license-text",
        ),
        pytest.param(
            lambda files: setitem(
                files, "other.dist-info/METADATA", files[WHEEL_METADATA]
            ),
            id="duplicate-metadata",
        ),
        pytest.param(
            lambda files: setitem(
                files,
                WHEEL_METADATA,
                files[WHEEL_METADATA].replace(b"Name: hoimin", b"Name: other"),
            ),
            id="wrong-project",
        ),
        pytest.param(
            lambda files: setitem(
                files,
                WHEEL_METADATA,
                files[WHEEL_METADATA].replace(b">=3.14,<3.16", b">=3.8"),
            ),
            id="wrong-python",
        ),
    ],
)
def test_rejects_invalid_wheel_contents(
    release_assets: Path, corrupt: Callable[[dict[str, bytes]], object]
) -> None:
    wheel = release_assets / "hoimin-1.2.3-py3-none-win_amd64.whl"
    with zipfile.ZipFile(wheel) as archive:
        files = {name: archive.read(name) for name in archive.namelist()}
    corrupt(files)
    with zipfile.ZipFile(wheel, "w") as archive:
        for name, contents in files.items():
            archive.writestr(name, contents)
    write_checksums(release_assets)
    result = prepare(release_assets)

    assert result.returncode != 0
    assert not (release_assets.parent / "dist").exists()


@pytest.mark.parametrize("tag", ["main", "v1.2.3-dev.1", "v01.2.3", "v1.2.3;echo oops"])
def test_rejects_nonstable_tags(release_assets: Path, tag: str) -> None:
    observed_result = prepare(release_assets, tag)

    assert observed_result.returncode != 0
    assert not (release_assets.parent / "dist").exists()


@pytest.mark.parametrize(
    ("field", "value"),
    [("isDraft", True), ("isPrerelease", True), ("tagName", "v9.9.9")],
)
def test_requires_matching_published_release(
    release_assets: Path, field: str, *, value: str | bool
) -> None:
    state = {"tagName": "v1.2.3", "isDraft": False, "isPrerelease": False}
    state[field] = value
    (release_assets.parent / "release.json").write_text(json.dumps(state))

    observed_result = prepare(release_assets)

    assert observed_result.returncode != 0
    assert not (release_assets.parent / "dist").exists()


def test_pypi_workflow_keeps_oidc_in_protected_upload_job() -> None:
    workflow = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())

    prepare_job = workflow["jobs"]["pypi-prepare"]

    publish = workflow["jobs"]["pypi-publish"]

    download, verify, upload = publish["steps"]

    assert workflow["permissions"] == {"contents": "read"}
    assert "github.ref == 'refs/heads/main'" in prepare_job["if"]
    assert "github.repository == 'HayaoSuzuki/hoimin'" in prepare_job["if"]
    assert "id-token" not in prepare_job.get("permissions", {})
    assert publish["needs"] == ["pypi-prepare", "pypi-inspect"]
    assert publish["environment"]["name"] == "pypi"
    assert publish["permissions"] == {"id-token": "write"}
    assert download["uses"].startswith("actions/download-artifact@")
    assert "uses" not in verify
    assert upload["uses"].startswith("pypa/gh-action-pypi-publish@")
    assert upload["with"]["packages-dir"] == "dist/"
    assert "password" not in upload["with"]
    assert upload["with"].get("skip-existing", False) is False


def test_staging_and_artifact_upload_must_succeed_before_index_inspection() -> None:
    jobs = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())["jobs"]
    prepare = jobs["pypi-prepare"]
    stage_step, upload_step = prepare["steps"][-2:]
    script = stage_step["run"]

    assert stage_step["id"] == "prepare"
    assert script.index("set -euo pipefail") < script.index(
        "tools.pypi_provenance stage"
    )
    artifact_output = (
        'echo "artifact=pypi-wheels-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT-$commit"'
    )
    assert script.index("--output dist") < script.index(artifact_output)
    assert script.index(artifact_output) < script.index('>> "$GITHUB_OUTPUT"')
    assert upload_step["uses"].startswith("actions/upload-artifact@")
    assert upload_step["id"] == "upload"
    assert upload_step["with"]["path"] == "dist/*"
    assert upload_step["with"]["name"] == "${{ steps.prepare.outputs.artifact }}"
    assert (
        prepare["outputs"]["artifact-id"] == "${{ steps.upload.outputs.artifact-id }}"
    )
    assert upload_step["with"]["if-no-files-found"] == "error"
    assert upload_step["with"].get("overwrite", False) is False
    assert "if" not in stage_step
    assert "if" not in upload_step
    assert all(
        "continue-on-error" not in step for step in (prepare, stage_step, upload_step)
    )
    inspect = jobs["testpypi-inspect"]
    assert inspect["needs"] == ["pypi-prepare"]
    assert inspect["if"] == "!cancelled() && needs.pypi-prepare.result == 'success'"


@pytest.mark.parametrize("index", ["testpypi", "pypi"])
def test_upload_group_serializes_cached_inspection_decisions(index: str) -> None:
    workflow = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())
    jobs = workflow["jobs"]
    inspect_name = f"{index}-inspect"
    publish_name = f"{index}-publish"
    inspect = jobs[inspect_name]
    publish = jobs[publish_name]

    assert "concurrency" not in inspect
    assert inspect["outputs"]["published"] == "${{ steps.inspect.outputs.published }}"
    assert publish["needs"] == ["pypi-prepare", inspect_name]
    assert publish["concurrency"] == {
        "group": f"upload-{index}-${{{{ needs.pypi-prepare.outputs.tag }}}}",
        "cancel-in-progress": False,
    }
    assert all(
        step["if"] == f"needs.{inspect_name}.outputs.published == 'false'"
        for step in publish["steps"]
    )
    download, verify, upload = publish["steps"]
    assert download["with"] == {
        "artifact-ids": (
            "${{ needs.pypi-prepare.outputs.artifact-id || 'missing-artifact-id' }}"
        ),
        "path": "release-archive",
        "skip-decompress": True,
    }
    assert upload["with"].get("skip-existing", False) is False
    assert upload["with"].get("skip_existing", False) is False
    assert "continue-on-error" not in publish
    assert "continue-on-error" not in download
    assert "continue-on-error" not in verify
    assert upload["continue-on-error"] is True
    verify = jobs[index]
    assert verify["needs"] == ["pypi-prepare", inspect_name, publish_name]
    assert "if" not in verify
    assert "continue-on-error" not in verify
    verify_step = verify["steps"][-1]
    assert "python -m tools.pypi_provenance verify --index" in verify_step["run"]
    assert "if" not in verify_step
    assert "continue-on-error" not in verify_step
    production_inspection = jobs["pypi-inspect"]
    assert production_inspection["needs"] == ["pypi-prepare", "testpypi"]
    gate = production_inspection["if"]
    assert "needs.testpypi.result == 'success'" in gate
    assert "needs.pypi-prepare.outputs.production == 'true'" in gate


def test_sbom_checksums_do_not_change_pypi_payload(release_assets: Path) -> None:
    sbom = release_assets / "hoimin-v1.2.3-linux-x86_64-wheel.cdx.json"
    sbom.write_text('{"bomFormat":"CycloneDX"}')
    sums = release_assets / "SHA256SUMS"
    sums.write_text(
        sums.read_text()
        + hashlib.sha256(sbom.read_bytes()).hexdigest()
        + "  "
        + sbom.name
        + "\n"
    )
    result = prepare(release_assets)

    assert result.returncode == 0, result.stderr
    output = release_assets.parent / "dist"

    assert len(list(output.iterdir())) == 3
    assert all(path.suffix == ".whl" for path in output.iterdir())
    assert {path.name: path.read_bytes() for path in output.iterdir()} == {
        path.name: (release_assets / path.name).read_bytes()
        for path in output.iterdir()
    }
