from __future__ import annotations

import json
import re
import shutil
import sys
import tomllib
from collections.abc import Generator, Mapping
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from pathlib import Path
from subprocess import CompletedProcess
from threading import Event
from typing import Literal, NotRequired, TypedDict
from unittest.mock import patch

import pytest
from test_release import command, git
from test_release import release as run_release

from tools import release, release_version

ROOT = Path(__file__).resolve().parents[1]
FILES = ("Cargo.toml", "pyproject.toml", "Cargo.lock", "uv.lock")
HEADERS = {
    "workspace": "[workspace.package]",
    "project": '[project]\nname = "hoimin"',
    "cli": '[[package]]\nname = "hoimin-cli"',
    "budget_math": '[[package]]\nname = "hoimin-budget-math"',
    "core": '[[package]]\nname = "hoimin-core"',
    "python": '[[package]]\nname = "hoimin-python"',
    "lock_project": '[[package]]\nname = "hoimin"',
}
CARGO_DEPENDENCY_HEADER = '\n[[package]]\nname = "zstd-sys"\n'


class LockedOverlap(TypedDict):
    first_version: str
    second_version: str
    competing_result: str
    while_busy: dict[str, Literal["original", "first"]]
    after_first: dict[str, Literal["first"]]
    after_retry: dict[str, Literal["second"]]


type FileSources = dict[str, Literal["original", "updated"]]


class RecoveryState(TypedDict):
    before_retry: FileSources
    retry_result: str
    retry_sources: FileSources


class ReplacementFailure(RecoveryState):
    file: str
    installed: bool
    result: str


class ProcessExit(RecoveryState):
    completed: int
    abandoned: list[str]
    after_retry_stage: str


class InterruptedReclaim(TypedDict):
    first_installations: int
    before_retry: FileSources
    remaining: list[str]
    retry_version: str
    after_retry_stage: str


class StageCase(TypedDict):
    input: str
    updated: bool
    after: str


class ReplacementRecovery(TypedDict):
    failures: list[ReplacementFailure]
    exits: list[ProcessExit]
    interrupted_reclaim: InterruptedReclaim
    stage_cases: list[StageCase]


class TextFixture(TypedDict):
    id: str
    version: str
    input: dict[str, str]
    expected: dict[str, str]
    interrupt_after: int | None
    before_retry: dict[str, str] | None


class Fixture(TypedDict):
    version: str
    replacement_recovery: NotRequired[ReplacementRecovery]
    locked_overlap: NotRequired[LockedOverlap]
    text_fixtures: NotRequired[list[TextFixture]]


class WriteError(OSError):
    """The scripted write reported an error at the selected file."""


def version_fixtures() -> list[Fixture]:
    path = ROOT / "formal/HoiminOracle/corpus/release-version-write.jsonl"
    return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()]


def replacement_recovery_fixture() -> Fixture:
    return next(row for row in version_fixtures() if "replacement_recovery" in row)


@contextmanager
def interrupt_cargo_lock_write(*, report_failure: bool) -> Generator[None]:
    write = Path.write_text

    def stop_before_dependency(
        path: Path, text: str, *, encoding: str, newline: str | None = None
    ) -> int:
        if path.name == "Cargo.lock":
            prefix, separator, _ = text.partition(CARGO_DEPENDENCY_HEADER)
            assert separator == CARGO_DEPENDENCY_HEADER
            write(path, prefix, encoding=encoding, newline=newline)
            if report_failure:
                raise WriteError(path.name)
            return len(text)
        return write(path, text, encoding=encoding, newline=newline)

    with patch.object(
        Path, "write_text", autospec=True, side_effect=stop_before_dependency
    ):
        yield


def copy_repository_version_files(directory: Path) -> None:
    for filename in FILES:
        shutil.copyfile(ROOT / filename, directory / filename)


def add_manifest_version_examples(root: Path) -> tuple[str, str]:
    cargo_manifest = root / "Cargo.toml"
    python_manifest = root / "pyproject.toml"
    cargo_before = tomllib.loads(cargo_manifest.read_text(encoding="utf-8"))
    python_before = tomllib.loads(python_manifest.read_text(encoding="utf-8"))
    cargo_version = cargo_before["workspace"]["package"]["version"]
    python_version = python_before["project"]["version"]
    assert isinstance(cargo_version, str)
    assert isinstance(python_version, str)

    def add_documentation(path: Path, header: str, table: str, current: str) -> None:
        content = path.read_text(encoding="utf-8")
        setting = f'version = "{current}"'
        assert f"{header}\n{setting}" in content
        content = content.replace(
            f"{header}\n{setting}",
            f"{header}\n# Current release version\n{setting}",
            1,
        )
        content += f"\n{table}\nversion-example = '''\n{header}\n{setting}\n'''\n"
        tomllib.loads(content)
        path.write_text(content, encoding="utf-8")

    add_documentation(
        cargo_manifest,
        HEADERS["workspace"],
        "[workspace.metadata.documentation]",
        cargo_version,
    )
    add_documentation(
        python_manifest,
        HEADERS["project"],
        "[tool.hoimin.documentation]",
        python_version,
    )
    return cargo_version, python_version


def test_version_cli_updates_toml_fields_and_preserves_examples(tmp_path: Path) -> None:
    copy_repository_version_files(tmp_path)
    cargo_version, python_version = add_manifest_version_examples(tmp_path)
    result = run_release(tmp_path, "set-version", "1.2.3-dev.7")
    assert result.returncode == 0, result.stderr

    cargo_manifest = tmp_path / "Cargo.toml"
    python_manifest = tmp_path / "pyproject.toml"
    workspace = tomllib.loads(cargo_manifest.read_text(encoding="utf-8"))["workspace"]
    project = tomllib.loads(python_manifest.read_text(encoding="utf-8"))
    assert workspace["package"]["version"] == "1.2.3-dev.7"
    assert project["project"]["version"] == "1.2.3.dev7"
    cargo_example = workspace["metadata"]["documentation"]["version-example"]
    python_example = project["tool"]["hoimin"]["documentation"]["version-example"]
    assert cargo_example == f'{HEADERS["workspace"]}\nversion = "{cargo_version}"\n'
    assert python_example == f'{HEADERS["project"]}\nversion = "{python_version}"\n'

    cargo_lock = tmp_path / "Cargo.lock"
    uv_lock = tmp_path / "uv.lock"
    cargo_packages = tomllib.loads(cargo_lock.read_text(encoding="utf-8"))["package"]
    python_packages = tomllib.loads(uv_lock.read_text(encoding="utf-8"))["package"]
    (cli,) = (package for package in cargo_packages if package["name"] == "hoimin-cli")
    (wheel,) = (package for package in python_packages if package["name"] == "hoimin")
    assert cli["version"] == "1.2.3-dev.7"
    assert wheel["version"] == "1.2.3.dev7"


def test_release_checkout_keeps_lf_with_git_autocrlf(tmp_path: Path) -> None:
    copy_repository_version_files(tmp_path)
    shutil.copyfile(ROOT / ".gitattributes", tmp_path / ".gitattributes")
    git(tmp_path, "init", "--quiet")
    git(tmp_path, "config", "core.autocrlf", "true")
    git(tmp_path, "config", "core.safecrlf", "false")
    git(tmp_path, "add", "--", ".gitattributes", *FILES)
    for filename in FILES:
        (tmp_path / filename).unlink()
    git(tmp_path, "checkout-index", "--", *FILES)

    result = run_release(tmp_path, "set-version", "1.2.3-dev.7")

    assert result.returncode == 0, result.stderr
    for filename in FILES:
        assert b"\r\n" not in (tmp_path / filename).read_bytes(), filename


@pytest.mark.parametrize("layout", ["crlf", "mixed_without_final_newline"])
def test_version_cli_preserves_newlines_in_the_checkout(
    tmp_path: Path, layout: str
) -> None:
    copy_repository_version_files(tmp_path)
    expected = {}
    for filename in FILES:
        path = tmp_path / filename
        lines = path.read_bytes().splitlines()
        if layout == "crlf":
            contents = b"\r\n".join(lines) + b"\r\n"
        else:
            terminated = b"".join(
                line + (b"\r\n" if index % 2 == 0 else b"\n")
                for index, line in enumerate(lines[:-1])
            )
            contents = terminated + lines[-1]
        path.write_bytes(contents)
        expected[filename] = re.findall(rb"\r?\n", contents)

    result = run_release(tmp_path, "set-version", "1.2.3-dev.7")

    assert result.returncode == 0, result.stderr
    assert {
        filename: re.findall(rb"\r?\n", (tmp_path / filename).read_bytes())
        for filename in FILES
    } == expected


def version_file_bytes(root: Path) -> dict[str, bytes]:
    return {
        name: (root / name).read_bytes() for name in FILES if (root / name).is_file()
    }


def expected_recovery_bytes(
    references: dict[str, dict[str, bytes]], sources: Mapping[str, str]
) -> dict[str, bytes]:
    return {name: references[source][name] for name, source in sources.items()}


@pytest.mark.parametrize(
    ("lock_damage", "error"),
    [
        ("missing", r"^missing packages in uv\.lock: hoimin$"),
        ("duplicate", r"^duplicate package 'hoimin' in uv\.lock$"),
        ("invalid_toml", r"(?i)unexpected|invalid|end of file"),
    ],
)
def test_version_plan_rejects_invalid_metadata(
    tmp_path: Path, lock_damage: str, error: str
) -> None:
    copy_repository_version_files(tmp_path)
    lock = tmp_path / "uv.lock"
    contents = lock.read_text(encoding="utf-8")
    if lock_damage == "missing":
        contents = contents.replace(
            'name = "hoimin"\nversion =', 'name = "other"\nversion ='
        )
    elif lock_damage == "duplicate":
        contents += '\n[[package]]\nname = "hoimin"\nversion = "0.16.0"\n'
    else:
        contents += "\n[unclosed"
    lock.write_text(contents, encoding="utf-8")
    original = version_file_bytes(tmp_path)

    with pytest.raises(ValueError, match=error):
        release.set_version(tmp_path, "1.2.3-dev.7")

    assert version_file_bytes(tmp_path) == original


def test_version_replacement_separates_hard_linked_paths(tmp_path: Path) -> None:
    copy_repository_version_files(tmp_path)
    cargo_manifest = tmp_path / "Cargo.toml"
    python_lock = tmp_path / "uv.lock"
    # A single TOML document can contain both the workspace metadata and the
    # Python lock records. The two installed drafts must become independent.
    shared = (
        python_lock.read_text(encoding="utf-8")
        + '\n[workspace.package]\nversion = "0.16.0"\n'
    )
    cargo_manifest.write_text(shared, encoding="utf-8")
    python_lock.unlink()
    python_lock.hardlink_to(cargo_manifest)
    assert python_lock.samefile(cargo_manifest)

    release.set_version(tmp_path, "1.2.3-dev.7")

    assert not python_lock.samefile(cargo_manifest)
    workspace = tomllib.loads(cargo_manifest.read_text(encoding="utf-8"))["workspace"]
    packages = tomllib.loads(python_lock.read_text(encoding="utf-8"))["package"]
    assert workspace["package"]["version"] == "1.2.3-dev.7"
    (hoimin,) = (package for package in packages if package["name"] == "hoimin")
    assert hoimin["version"] == "1.2.3.dev7"
    installed = version_file_bytes(tmp_path)
    release.set_version(tmp_path, "1.2.3-dev.7")
    assert version_file_bytes(tmp_path) == installed


@pytest.mark.parametrize("report_failure", [True, False])
def test_version_staging_preserves_the_checkout_after_partial_write(
    tmp_path: Path, *, report_failure: bool
) -> None:
    checkout = tmp_path / "checkout"
    reference = tmp_path / "reference"
    for directory in (checkout, reference):
        directory.mkdir()
        copy_repository_version_files(directory)
    original = version_file_bytes(checkout)
    version = "1.2.3-dev.4"
    release.set_version(reference, version)

    error = (
        r"^Cargo\.lock$"
        if report_failure
        else r"^incomplete staged version file: Cargo\.lock$"
    )
    with (
        interrupt_cargo_lock_write(report_failure=report_failure),
        pytest.raises(OSError, match=error),
    ):
        release.set_version(checkout, version)

    assert version_file_bytes(checkout) == original
    assert not list(checkout.glob(".release-versions-*"))

    release.set_version(checkout, version)

    assert version_file_bytes(checkout) == version_file_bytes(reference)


@pytest.mark.parametrize(
    "failure",
    replacement_recovery_fixture()["replacement_recovery"]["failures"],
    ids=lambda row: f"{row['file']}-{'after' if row['installed'] else 'before'}",
)
def test_version_staging_retry_after_replacement_error(
    tmp_path: Path, failure: ReplacementFailure
) -> None:
    checkout = tmp_path / "checkout"
    reference = tmp_path / "reference"
    for directory in (checkout, reference):
        directory.mkdir()
        copy_repository_version_files(directory)
    original = version_file_bytes(checkout)
    version = replacement_recovery_fixture()["version"]
    release.set_version(reference, version)
    updated = version_file_bytes(reference)
    assert all(original[name] != updated[name] for name in FILES)
    references = {"original": original, "updated": updated}
    filename = failure["file"]
    replace = Path.replace

    def fail_at_selected_replacement(source: Path, target: Path) -> Path:
        if target != checkout / filename:
            return replace(source, target)
        if failure["installed"]:
            replace(source, target)
        raise WriteError(target.name)

    error_match = rf"^{re.escape(failure['result'].removeprefix('write_failed:'))}$"
    with (
        patch.object(
            Path, "replace", autospec=True, side_effect=fail_at_selected_replacement
        ),
        pytest.raises(WriteError, match=error_match),
    ):
        release.set_version(checkout, version)

    assert version_file_bytes(checkout) == expected_recovery_bytes(
        references, failure["before_retry"]
    )
    assert not list(checkout.glob(".release-versions-*"))

    assert failure["retry_result"] == "updated"
    release.set_version(checkout, version)

    assert version_file_bytes(checkout) == expected_recovery_bytes(
        references, failure["retry_sources"]
    )


def install_locked_version_in_subprocess(
    root: Path,
    version: str,
    *,
    stop_after: int | None = None,
    stop_during_reclaim: bool = False,
) -> CompletedProcess[str]:
    return command(
        sys.executable,
        "-c",
        """\
import os
import sys
from pathlib import Path
from unittest.mock import patch

from tools import release
from tools.release_version import VERSION_STAGE

root = Path(sys.argv[1])
version = sys.argv[2]

def stop_after_replacements(remaining):
    replace = Path.replace

    def replace_then_exit(source, target):
        nonlocal remaining
        if remaining == 0:
            os._exit(74)
        installed = replace(source, target)
        remaining -= 1
        if remaining == 0:
            os._exit(74)
        return installed

    return patch.object(Path, "replace", autospec=True, side_effect=replace_then_exit)

def stop_after_discard():
    unlink = Path.unlink

    def unlink_then_exit(path, *, missing_ok=False):
        had_draft = path.parent == root / VERSION_STAGE and path.is_file()
        unlink(path, missing_ok=missing_ok)
        if had_draft:
            os._exit(74)

    return patch.object(Path, "unlink", autospec=True, side_effect=unlink_then_exit)

try:
    if sys.argv[4] == "reclaim":
        with stop_after_discard():
            release.set_version(root, version)
    elif sys.argv[3]:
        with stop_after_replacements(int(sys.argv[3])):
            release.set_version(root, version)
    else:
        release.set_version(root, version)
except BlockingIOError:
    raise SystemExit(75) from None
""",
        str(root),
        version,
        "" if stop_after is None else str(stop_after),
        "reclaim" if stop_during_reclaim else "",
        cwd=ROOT,
    )


def test_version_update_lock_survives_manifest_replacement(tmp_path: Path) -> None:
    checkout = tmp_path / "checkout"
    first_reference = tmp_path / "first"
    second_reference = tmp_path / "second"
    for directory in (checkout, first_reference, second_reference):
        directory.mkdir()
        copy_repository_version_files(directory)

    expected = next(
        row["locked_overlap"] for row in version_fixtures() if "locked_overlap" in row
    )
    first_version = expected["first_version"]
    second_version = expected["second_version"]
    release.set_version(first_reference, first_version)
    release.set_version(second_reference, second_version)
    references = {
        "original": version_file_bytes(checkout),
        "first": version_file_bytes(first_reference),
        "second": version_file_bytes(second_reference),
    }

    manifest = checkout / "Cargo.toml"
    replaced_manifest = Event()
    finish_first = Event()
    replace = Path.replace

    def pause_after_replacement(source: Path, target: Path) -> Path:
        moved = replace(source, target)
        if target == manifest:
            replaced_manifest.set()
            assert finish_first.wait(timeout=20), "competing process did not finish"
        return moved

    with (
        patch.object(
            Path, "replace", autospec=True, side_effect=pause_after_replacement
        ),
        ThreadPoolExecutor(max_workers=1) as pool,
    ):
        first = pool.submit(release.set_version, checkout, first_version)
        try:
            assert replaced_manifest.wait(timeout=10), "first manifest not replaced"
            competing = install_locked_version_in_subprocess(checkout, second_version)
            assert expected["competing_result"] == "busy"
            assert competing.returncode == 75, competing.stderr
            assert version_file_bytes(checkout) == expected_recovery_bytes(
                references, expected["while_busy"]
            )
        finally:
            finish_first.set()
        first.result(timeout=10)

    assert version_file_bytes(checkout) == expected_recovery_bytes(
        references, expected["after_first"]
    )
    retry = install_locked_version_in_subprocess(checkout, second_version)
    assert retry.returncode == 0, retry.stderr
    assert version_file_bytes(checkout) == expected_recovery_bytes(
        references, expected["after_retry"]
    )


@pytest.mark.parametrize(
    "exited",
    replacement_recovery_fixture()["replacement_recovery"]["exits"],
    ids=lambda row: str(row["completed"]),
)
def test_locked_version_update_can_retry_after_abrupt_exit(
    tmp_path: Path, exited: ProcessExit
) -> None:
    checkout = tmp_path / "checkout"
    reference = tmp_path / "reference"
    for directory in (checkout, reference):
        directory.mkdir()
        copy_repository_version_files(directory)
    original = version_file_bytes(checkout)
    version = replacement_recovery_fixture()["version"]
    release.set_version(reference, version)
    complete = version_file_bytes(reference)
    references = {"original": original, "updated": complete}

    interrupted = install_locked_version_in_subprocess(
        checkout, version, stop_after=exited["completed"]
    )

    assert interrupted.returncode == 74, interrupted.stderr
    assert {
        name: (checkout / name).read_bytes() for name in FILES
    } == expected_recovery_bytes(references, exited["before_retry"])
    abandoned = checkout / release_version.VERSION_STAGE
    assert (abandoned / release_version.VERSION_STAGE_MARKER).is_file()
    staged = {name: complete[name] for name in exited["abandoned"]}
    assert version_file_bytes(abandoned) == staged

    assert exited["retry_result"] == "updated"
    retry = install_locked_version_in_subprocess(checkout, version)

    assert retry.returncode == 0, retry.stderr
    assert {
        name: (checkout / name).read_bytes() for name in FILES
    } == expected_recovery_bytes(references, exited["retry_sources"])
    assert exited["after_retry_stage"] == "missing"
    assert not abandoned.exists()


def test_version_update_can_retry_after_an_exit_during_reclaim(tmp_path: Path) -> None:
    checkout = tmp_path / "checkout"
    first = tmp_path / "first"
    last = tmp_path / "last"
    for directory in (checkout, first, last):
        directory.mkdir()
        copy_repository_version_files(directory)
    fixture = replacement_recovery_fixture()
    expected = fixture["replacement_recovery"]["interrupted_reclaim"]
    release.set_version(first, fixture["version"])
    release.set_version(last, expected["retry_version"])
    original = version_file_bytes(checkout)
    staged = version_file_bytes(first)

    interrupted = install_locked_version_in_subprocess(
        checkout, fixture["version"], stop_after=expected["first_installations"]
    )
    assert interrupted.returncode == 74, interrupted.stderr
    interrupted_again = install_locked_version_in_subprocess(
        checkout, expected["retry_version"], stop_during_reclaim=True
    )
    assert interrupted_again.returncode == 74, interrupted_again.stderr
    directory = checkout / release_version.VERSION_STAGE
    assert (directory / release_version.VERSION_STAGE_MARKER).is_file()
    remaining = {name: staged[name] for name in expected["remaining"]}
    assert version_file_bytes(directory) == remaining
    assert version_file_bytes(checkout) == expected_recovery_bytes(
        {"original": original, "updated": staged}, expected["before_retry"]
    )

    completed = install_locked_version_in_subprocess(
        checkout, expected["retry_version"]
    )
    assert completed.returncode == 0, completed.stderr
    assert version_file_bytes(checkout) == version_file_bytes(last)
    assert expected["after_retry_stage"] == "missing"
    assert not directory.exists()


@pytest.mark.parametrize(
    "case",
    replacement_recovery_fixture()["replacement_recovery"]["stage_cases"],
    ids=lambda row: row["input"],
)
def test_version_stage_admission_matches_lean(tmp_path: Path, case: StageCase) -> None:
    copy_repository_version_files(tmp_path)
    stage = tmp_path / release_version.VERSION_STAGE
    stage.mkdir()
    marker = stage / release_version.VERSION_STAGE_MARKER
    if case["input"] in {"marked_draft", "unexpected_in_marked", "linked_draft"}:
        marker.touch()
    if case["input"] == "marked_draft":
        (stage / "Cargo.lock").write_bytes(b"[incomplete")
    elif case["input"] in {"unmarked_occupied", "unexpected_in_marked"}:
        (stage / "notes").write_bytes(b"keep this file")
    elif case["input"] == "linked_draft":
        (stage / "Cargo.lock").hardlink_to(tmp_path / "Cargo.lock")
    contents = {path.name: path.read_bytes() for path in stage.iterdir()}
    original = version_file_bytes(tmp_path)
    version = replacement_recovery_fixture()["version"]

    if case["updated"]:
        release.set_version(tmp_path, version)
        assert case["after"] == "missing"
        assert not stage.exists()
        assert version_file_bytes(tmp_path) != original
    else:
        with pytest.raises(ValueError, match="version staging"):
            release.set_version(tmp_path, version)
        assert case["after"] == "occupied"
        assert version_file_bytes(tmp_path) == original
        assert {path.name: path.read_bytes() for path in stage.iterdir()} == contents


@pytest.mark.parametrize(
    "case",
    replacement_recovery_fixture()["text_fixtures"],
    ids=lambda row: row["id"],
)
def test_formatted_version_files_match_lean_bytes(
    tmp_path: Path, case: TextFixture
) -> None:
    for name, text in case["input"].items():
        (tmp_path / name).write_bytes(text.encode("utf-8"))
    version = case["version"]
    if case["interrupt_after"] is not None:
        interrupted = install_locked_version_in_subprocess(
            tmp_path, version, stop_after=case["interrupt_after"]
        )
        assert interrupted.returncode == 74, interrupted.stderr
        before_retry = case["before_retry"]
        assert before_retry is not None
        assert version_file_bytes(tmp_path) == {
            name: text.encode("utf-8") for name, text in before_retry.items()
        }

    expected = {name: text.encode("utf-8") for name, text in case["expected"].items()}
    result = run_release(tmp_path, "set-version", version)
    assert result.returncode == 0, result.stderr
    assert version_file_bytes(tmp_path) == expected
    retry = run_release(tmp_path, "set-version", version)
    assert retry.returncode == 0, retry.stderr
    assert version_file_bytes(tmp_path) == expected
