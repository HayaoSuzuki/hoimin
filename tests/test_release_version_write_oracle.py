from __future__ import annotations

import errno
import json
import os
import re
import shutil
import sys
import tomllib
from collections.abc import Generator
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
from dataclasses import dataclass, field
from pathlib import Path
from subprocess import CompletedProcess
from tempfile import TemporaryDirectory
from threading import Event
from typing import Literal, NotRequired, TypedDict
from unittest.mock import patch

import pytest
from test_release import command
from test_release import release as run_release

from tools import release

ROOT = Path(__file__).resolve().parents[1]
READ_PLAN = (
    ("workspace", "Cargo.toml"),
    ("project", "pyproject.toml"),
    ("cli", "Cargo.lock"),
    ("budget_math", "Cargo.lock"),
    ("core", "Cargo.lock"),
    ("python", "Cargo.lock"),
    ("lock_project", "uv.lock"),
)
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
TRAILER = '# Existing unrelated metadata\nother-version = "0.16.0"\n'
PREFIX = b"["
CARGO_DEPENDENCY_HEADER = '\n[[package]]\nname = "zstd-sys"\n'


class Row(TypedDict):
    target: str
    version: str
    adjacent: bool
    in_literal: bool


class Contents(TypedDict, total=False):
    kind: str
    crlf: bool
    rows: list[Row]
    trailing_data: bool


class Expected(TypedDict):
    disk: dict[str, Contents]
    reads: list[str]
    writes: list[str]
    result: str


class Overlap(TypedDict):
    second_version: str
    first_result: str
    second_result: str
    final_sources: dict[str, Literal["first", "second"]]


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


class ReplacementRecovery(TypedDict):
    failures: list[ReplacementFailure]
    exits: list[ProcessExit]


class Fixture(TypedDict):
    schema: int
    mode: str
    id: str
    version: str
    initial: dict[str, Contents]
    read_overrides: dict[str, Contents]
    transfers: dict[str, str]
    shared_paths: NotRequired[dict[str, str]]
    expected: Expected
    retry_expected: Expected | None
    overlap: NotRequired[Overlap]
    replacement_recovery: NotRequired[ReplacementRecovery]


class WriteError(OSError):
    """The scripted write reported an error at the selected file."""


def version_fixtures() -> list[Fixture]:
    path = ROOT / "formal/HoiminOracle/corpus/release-version-write.jsonl"
    return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()]


def replacement_recovery_fixture() -> Fixture:
    return next(row for row in version_fixtures() if "replacement_recovery" in row)


def render_row(row: Row) -> str:
    separator = "\n" if row["adjacent"] else "\n# existing comment between keys\n"
    text = HEADERS[row["target"]] + separator + f'version = "{row["version"]}"\n'
    if row["in_literal"]:
        return "existing-note = '''\n" + text + "'''\n\n"
    return text + "\n"


def render(contents: Contents) -> bytes | None:
    if contents["kind"] != "document":
        return {"fragment": PREFIX, "absent": None, "invalid_utf8": b"\xff"}[
            contents["kind"]
        ]
    text = "".join(map(render_row, contents["rows"]))
    if contents["trailing_data"]:
        text += TRAILER
    if contents["crlf"]:
        text = text.replace("\n", "\r\n")
    return text.encode("utf-8")


@dataclass
class Replay:
    root: Path
    overrides: dict[str, Contents]
    transfers: dict[str, str]
    reads: list[str] = field(default_factory=list)
    writes: list[str] = field(default_factory=list)

    def run(self, version: str) -> str:
        read_text = Path.read_text
        write_text = Path.write_text

        def read_at_edit(path: Path, *, encoding: str) -> str:
            edit, filename = READ_PLAN[len(self.reads)]
            assert path == self.root / filename
            self.reads.append(edit)
            if edit not in self.overrides:
                return read_text(path, encoding=encoding)
            content = render(self.overrides[edit])
            if content is None:
                msg = "scripted unavailable read"
                raise FileNotFoundError(errno.ENOENT, msg, path)
            return content.decode(encoding).replace("\r\n", "\n")

        def write_with_fault(
            path: Path, text: str, *, encoding: str, newline: str | None = None
        ) -> int:
            assert path.parent == self.root
            assert path.name in FILES
            self.writes.append(path.name)
            transfer = self.transfers.get(path.name, "saved")
            if transfer == "refused":
                msg = path.name
                raise WriteError(msg)
            payload = payload_before_fault(transfer, text)
            length = write_text(
                path,
                payload,
                encoding=encoding,
                newline="\r\n" if newline is None else newline,
            )
            if transfer != "saved":
                msg = path.name
                raise WriteError(msg)
            return length

        with ExitStack() as mocks:
            mocks.enter_context(
                patch.object(Path, "read_text", autospec=True, side_effect=read_at_edit)
            )
            mocks.enter_context(
                patch.object(
                    Path, "write_text", autospec=True, side_effect=write_with_fault
                )
            )
            try:
                release.set_version(self.root, version)
            except (OSError, ValueError) as error:
                return self.classify(error)
        return "updated"

    def classify(self, error: OSError | ValueError) -> str:
        if isinstance(error, WriteError):
            return f"write_failed:{error}"
        if str(error).startswith("invalid release version:"):
            return "invalid_version"
        edit, filename = READ_PLAN[len(self.reads) - 1]
        if isinstance(error, FileNotFoundError) and error.filename is not None:
            assert Path(error.filename) == self.root / filename
            return f"missing_file:{filename}"
        if isinstance(error, UnicodeDecodeError):
            return f"invalid_encoding:{filename}"
        if str(error) == f"expected exactly one package version in {filename}":
            return f"wrong_count:{edit}"
        raise error


def payload_before_fault(transfer: str, text: str) -> str:
    if transfer == "truncated":
        return ""
    if transfer == "wrote_prefix":
        assert text.startswith(PREFIX.decode("utf-8"))
        return text[: len(PREFIX)]
    if transfer == "lost_trailing_data":
        assert text.endswith(TRAILER)
        return text.removesuffix(TRAILER)
    assert transfer in {"saved", "saved_then_failed"}
    return text


def compare(replay: Replay, result: str, expected: Expected) -> None:
    assert result == expected["result"]
    assert replay.reads == expected["reads"]
    assert replay.writes == expected["writes"]
    for filename in FILES:
        path = replay.root / filename
        wanted = render(expected["disk"][filename])
        if wanted is None:
            assert not path.exists()
        else:
            assert path.read_bytes() == wanted


def materialize_initial_files(root: Path, fixture: Fixture) -> None:
    shared_paths = fixture.get("shared_paths", {})
    for filename in FILES:
        if filename in shared_paths:
            continue
        payload = render(fixture["initial"][filename])
        if payload is not None:
            (root / filename).write_bytes(payload)
    for filename, representative in shared_paths.items():
        assert fixture["initial"][filename] == fixture["initial"][representative]
        path = root / filename
        target = root / representative
        path.hardlink_to(target)
        assert path.samefile(target)


@pytest.mark.parametrize(
    "fixture", [pytest.param(row, id=row["id"]) for row in version_fixtures()]
)
def test_release_version_write_matches_lean(tmp_path: Path, fixture: Fixture) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    materialize_initial_files(tmp_path, fixture)
    replay = Replay(tmp_path, fixture["read_overrides"], fixture["transfers"])
    first = replay.run(fixture["version"])
    compare(replay, first, fixture["expected"])
    if fixture["retry_expected"] is not None:
        retry = Replay(tmp_path, {}, {})
        retry_result = retry.run(fixture["version"])
        compare(retry, retry_result, fixture["retry_expected"])
    for filename, representative in fixture.get("shared_paths", {}).items():
        assert (tmp_path / filename).samefile(tmp_path / representative)


@contextmanager
def interrupt_cargo_lock_write() -> Generator[None]:
    write = Path.write_text

    def stop_before_dependency(
        path: Path, text: str, *, encoding: str, newline: str | None = None
    ) -> int:
        if path.name == "Cargo.lock":
            prefix, separator, _ = text.partition(CARGO_DEPENDENCY_HEADER)
            assert separator == CARGO_DEPENDENCY_HEADER
            write(path, prefix, encoding=encoding, newline=newline)
            raise WriteError(path.name)
        return write(path, text, encoding=encoding, newline=newline)

    with patch.object(
        Path, "write_text", autospec=True, side_effect=stop_before_dependency
    ):
        yield


def copy_repository_version_files(directory: Path) -> None:
    for filename in FILES:
        shutil.copyfile(ROOT / filename, directory / filename)


def test_retry_updates_versions_without_restoring_a_missing_cargo_dependency(
    tmp_path: Path,
) -> None:
    complete = tmp_path / "complete"
    interrupted = tmp_path / "interrupted"
    for directory in (complete, interrupted):
        directory.mkdir()
        copy_repository_version_files(directory)
    version = "1.2.3-dev.4"
    release.set_version(complete, version)

    cargo_lock = interrupted / "Cargo.lock"
    with (
        interrupt_cargo_lock_write(),
        pytest.raises(WriteError, match=r"^Cargo\.lock$"),
    ):
        release.set_version(interrupted, version)
    assert (interrupted / "uv.lock").read_bytes() == (ROOT / "uv.lock").read_bytes()

    release.set_version(interrupted, version)

    for filename in ("Cargo.toml", "pyproject.toml", "uv.lock"):
        expected = (complete / filename).read_bytes()
        assert (interrupted / filename).read_bytes() == expected
    original = (complete / "Cargo.lock").read_text(encoding="utf-8")
    retried = cargo_lock.read_text(encoding="utf-8")
    assert retried == original.partition(CARGO_DEPENDENCY_HEADER)[0]
    packages = tomllib.loads(retried)["package"]
    assert not any(package["name"] == "zstd-sys" for package in packages)
    (zstd_safe,) = (package for package in packages if package["name"] == "zstd-safe")
    assert "zstd-sys" in zstd_safe["dependencies"]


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


def test_version_cli_updates_toml_examples(tmp_path: Path) -> None:
    copy_repository_version_files(tmp_path)
    cargo_version, python_version = add_manifest_version_examples(tmp_path)
    result = run_release(tmp_path, "set-version", "1.2.3-dev.7")
    assert result.returncode == 0, result.stderr

    cargo_manifest = tmp_path / "Cargo.toml"
    python_manifest = tmp_path / "pyproject.toml"
    workspace = tomllib.loads(cargo_manifest.read_text(encoding="utf-8"))["workspace"]
    project = tomllib.loads(python_manifest.read_text(encoding="utf-8"))
    assert workspace["package"]["version"] == cargo_version
    assert project["project"]["version"] == python_version
    cargo_example = workspace["metadata"]["documentation"]["version-example"]
    python_example = project["tool"]["hoimin"]["documentation"]["version-example"]
    assert cargo_example == f'{HEADERS["workspace"]}\nversion = "1.2.3-dev.7"\n'
    assert python_example == f'{HEADERS["project"]}\nversion = "1.2.3.dev7"\n'

    cargo_lock = tmp_path / "Cargo.lock"
    uv_lock = tmp_path / "uv.lock"
    cargo_packages = tomllib.loads(cargo_lock.read_text(encoding="utf-8"))["package"]
    python_packages = tomllib.loads(uv_lock.read_text(encoding="utf-8"))["package"]
    (cli,) = (package for package in cargo_packages if package["name"] == "hoimin-cli")
    (wheel,) = (package for package in python_packages if package["name"] == "hoimin")
    assert cli["version"] == "1.2.3-dev.7"
    assert wheel["version"] == "1.2.3.dev7"


def install_validated_version_files(root: Path, version: str) -> None:
    python_version = version.replace("-dev.", ".dev")
    with TemporaryDirectory(dir=root) as directory:
        stage = Path(directory)
        for filename in FILES:
            shutil.copy2(root / filename, stage / filename)
        release.set_version(stage, version)

        cargo = tomllib.loads((stage / "Cargo.toml").read_text(encoding="utf-8"))
        python = tomllib.loads((stage / "pyproject.toml").read_text(encoding="utf-8"))
        for filename, actual, expected in (
            ("Cargo.toml", cargo["workspace"]["package"]["version"], version),
            ("pyproject.toml", python["project"]["version"], python_version),
        ):
            if actual != expected:
                msg = f"staged version mismatch in {filename}"
                raise ValueError(msg)

        for filename, names, expected in (
            (
                "Cargo.lock",
                {"hoimin-cli", "hoimin-budget-math", "hoimin-core", "hoimin-python"},
                version,
            ),
            ("uv.lock", {"hoimin"}, python_version),
        ):
            packages = tomllib.loads((stage / filename).read_text(encoding="utf-8"))[
                "package"
            ]
            actual = sorted(
                (package["name"], package["version"])
                for package in packages
                if package["name"] in names
            )
            if actual != sorted((name, expected) for name in names):
                msg = f"staged version mismatch in {filename}"
                raise ValueError(msg)

        for filename in FILES:
            (stage / filename).replace(root / filename)


def version_file_bytes(root: Path) -> dict[str, bytes]:
    return {path.name: path.read_bytes() for path in root.iterdir()}


def expected_recovery_bytes(
    references: dict[str, dict[str, bytes]], sources: FileSources
) -> dict[str, bytes]:
    return {name: references[source][name] for name, source in sources.items()}


@pytest.mark.parametrize("manifest", ["Cargo.toml", "pyproject.toml"])
def test_version_staging_refuses_manifest_example_edits(
    tmp_path: Path, manifest: str
) -> None:
    copy_repository_version_files(tmp_path)
    add_manifest_version_examples(tmp_path)
    other = "pyproject.toml" if manifest == "Cargo.toml" else "Cargo.toml"
    shutil.copyfile(ROOT / other, tmp_path / other)
    original = version_file_bytes(tmp_path)

    pattern = rf"^staged version mismatch in {re.escape(manifest)}$"
    with pytest.raises(ValueError, match=pattern):
        install_validated_version_files(tmp_path, "1.2.3-dev.7")

    assert version_file_bytes(tmp_path) == original


def test_version_staging_preserves_the_checkout_after_partial_write(
    tmp_path: Path,
) -> None:
    checkout = tmp_path / "checkout"
    reference = tmp_path / "reference"
    for directory in (checkout, reference):
        directory.mkdir()
        copy_repository_version_files(directory)
    original = version_file_bytes(checkout)
    version = "1.2.3-dev.4"
    release.set_version(reference, version)

    with (
        interrupt_cargo_lock_write(),
        pytest.raises(WriteError, match=r"^Cargo\.lock$"),
    ):
        install_validated_version_files(checkout, version)

    assert version_file_bytes(checkout) == original

    install_validated_version_files(checkout, version)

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
        install_validated_version_files(checkout, version)

    assert version_file_bytes(checkout) == expected_recovery_bytes(
        references, failure["before_retry"]
    )

    assert failure["retry_result"] == "updated"
    install_validated_version_files(checkout, version)

    assert version_file_bytes(checkout) == expected_recovery_bytes(
        references, failure["retry_sources"]
    )


@pytest.mark.parametrize("staged", [False, True], ids=["direct", "staged"])
@pytest.mark.parametrize(
    "fixture",
    [pytest.param(row, id=row["id"]) for row in version_fixtures() if "overlap" in row],
)
def test_overlapping_version_updates_follow_each_files_last_write(
    tmp_path: Path, fixture: Fixture, *, staged: bool
) -> None:
    checkout = tmp_path / "checkout"
    first_reference = tmp_path / "first"
    second_reference = tmp_path / "second"
    for directory in (checkout, first_reference, second_reference):
        directory.mkdir()
        copy_repository_version_files(directory)

    overlap = fixture["overlap"]
    first_version = fixture["version"]
    second_version = overlap["second_version"]
    assert overlap["first_result"] == overlap["second_result"] == "updated"
    release.set_version(first_reference, first_version)
    release.set_version(second_reference, second_version)
    first_bytes = version_file_bytes(first_reference)
    second_bytes = version_file_bytes(second_reference)

    first_manifest_written = Event()
    finish_first = Event()
    manifest = checkout / "Cargo.toml"
    write = Path.write_text
    replace = Path.replace

    def pause_after_manifest(path: Path) -> None:
        if path == manifest and not first_manifest_written.is_set():
            first_manifest_written.set()
            assert finish_first.wait(timeout=10), "second version update did not finish"

    def write_then_pause(
        path: Path, text: str, *, encoding: str, newline: str | None = None
    ) -> int:
        count = write(path, text, encoding=encoding, newline=newline)
        pause_after_manifest(path)
        return count

    def replace_then_pause(source: Path, target: Path) -> Path:
        result = replace(source, target)
        pause_after_manifest(target)
        return result

    update, operation, effect = (
        (install_validated_version_files, "replace", replace_then_pause)
        if staged
        else (release.set_version, "write_text", write_then_pause)
    )
    with (
        patch.object(Path, operation, autospec=True, side_effect=effect),
        ThreadPoolExecutor(max_workers=1) as pool,
    ):
        first = pool.submit(update, checkout, first_version)
        try:
            assert first_manifest_written.wait(timeout=10), "first manifest not written"
            assert manifest.read_bytes() == first_bytes["Cargo.toml"]
            update(checkout, second_version)
            after_second = {name: (checkout / name).read_bytes() for name in FILES}
            assert after_second == second_bytes
        finally:
            finish_first.set()
        first.result(timeout=10)

    references = {"first": first_bytes, "second": second_bytes}
    sources = overlap["final_sources"]
    expected = {name: references[source][name] for name, source in sources.items()}
    assert version_file_bytes(checkout) == expected


def install_version_files_with_lock(root: Path, target: Path, version: str) -> bool:
    fcntl = pytest.importorskip("fcntl")
    descriptor = os.open(target, os.O_RDONLY)
    try:
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return False
        install_validated_version_files(root, version)
        return True
    finally:
        os.close(descriptor)


def install_locked_version_in_subprocess(
    root: Path, target: Path, version: str, *, stop_after: int | None = None
) -> CompletedProcess[str]:
    return command(
        sys.executable,
        "-c",
        """\
import os
import sys
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, sys.argv[1])
from test_release_version_write_oracle import install_version_files_with_lock

root, lock_path = map(Path, sys.argv[2:4])
version = sys.argv[4]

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

if sys.argv[5]:
    with stop_after_replacements(int(sys.argv[5])):
        installed = install_version_files_with_lock(root, lock_path, version)
else:
    installed = install_version_files_with_lock(root, lock_path, version)
raise SystemExit(0 if installed else 75)
""",
        str(ROOT / "tests"),
        str(root),
        str(target),
        version,
        "" if stop_after is None else str(stop_after),
        cwd=ROOT,
    )


@pytest.mark.parametrize("lock_directory", [False, True], ids=["manifest", "checkout"])
def test_version_update_lock_tracks_the_checkout_across_replacement(
    tmp_path: Path, *, lock_directory: bool
) -> None:
    pytest.importorskip("fcntl")
    checkout = tmp_path / "checkout"
    first_reference = tmp_path / "first"
    second_reference = tmp_path / "second"
    for directory in (checkout, first_reference, second_reference):
        directory.mkdir()
        copy_repository_version_files(directory)

    fixture = next(
        row
        for row in version_fixtures()
        if row["id"] == "overlapping_distinct_versions_mix_files"
    )
    first_version = fixture["version"]
    second_version = fixture["overlap"]["second_version"]
    release.set_version(first_reference, first_version)
    release.set_version(second_reference, second_version)
    first_bytes = version_file_bytes(first_reference)
    second_bytes = version_file_bytes(second_reference)
    original = version_file_bytes(checkout)

    manifest = checkout / "Cargo.toml"
    lock_path = checkout if lock_directory else manifest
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
        first = pool.submit(
            install_version_files_with_lock, checkout, lock_path, first_version
        )
        try:
            assert replaced_manifest.wait(timeout=10), "first manifest not replaced"
            competing = install_locked_version_in_subprocess(
                checkout, lock_path, second_version
            )
            observed = {name: (checkout / name).read_bytes() for name in FILES}
            if lock_directory:
                assert competing.returncode == 75, competing.stderr
                assert observed == original | {"Cargo.toml": first_bytes["Cargo.toml"]}
            else:
                assert competing.returncode == 0, competing.stderr
                assert observed == second_bytes
        finally:
            finish_first.set()
        assert first.result(timeout=10)

    if lock_directory:
        assert version_file_bytes(checkout) == first_bytes
        retry = install_locked_version_in_subprocess(
            checkout, lock_path, second_version
        )
        assert retry.returncode == 0, retry.stderr
        assert version_file_bytes(checkout) == second_bytes
    else:
        references = {"first": first_bytes, "second": second_bytes}
        sources = fixture["overlap"]["final_sources"]
        expected = {name: references[source][name] for name, source in sources.items()}
        assert version_file_bytes(checkout) == expected


@pytest.mark.parametrize(
    "exited",
    replacement_recovery_fixture()["replacement_recovery"]["exits"],
    ids=lambda row: str(row["completed"]),
)
def test_locked_version_update_can_retry_after_abrupt_exit(
    tmp_path: Path, exited: ProcessExit
) -> None:
    pytest.importorskip("fcntl")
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
        checkout, checkout, version, stop_after=exited["completed"]
    )

    assert interrupted.returncode == 74, interrupted.stderr
    assert {
        name: (checkout / name).read_bytes() for name in FILES
    } == expected_recovery_bytes(references, exited["before_retry"])
    (abandoned,) = (path for path in checkout.iterdir() if path.is_dir())
    staged = {name: complete[name] for name in exited["abandoned"]}
    assert version_file_bytes(abandoned) == staged

    assert exited["retry_result"] == "updated"
    retry = install_locked_version_in_subprocess(checkout, checkout, version)

    assert retry.returncode == 0, retry.stderr
    assert {
        name: (checkout / name).read_bytes() for name in FILES
    } == expected_recovery_bytes(references, exited["retry_sources"])
    assert [path for path in checkout.iterdir() if path.is_dir()] == [abandoned]
    assert version_file_bytes(abandoned) == staged
