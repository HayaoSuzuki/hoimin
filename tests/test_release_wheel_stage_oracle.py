from __future__ import annotations

import gzip
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tarfile
import zipfile
from collections.abc import Iterator
from contextlib import AbstractContextManager, ExitStack
from dataclasses import dataclass, field
from pathlib import Path
from typing import BinaryIO, Literal, NotRequired, TypedDict, cast
from unittest.mock import patch

import pytest
from sbom_fixtures import COMMIT, attach_sboms, capture_file, source_tree
from test_pypi_release import write_wheel
from test_release import command, release_assets
from test_release import release as run_release
from wheel_smoke import wheel_metadata

from tools import release, sbom

ROOT = Path(__file__).resolve().parents[1]
WHEEL_STAGE_CORPUS = ROOT / "formal/HoiminOracle/corpus/release-wheel-stage.jsonl"
PREVIOUS = b"previous archive"
REBUILT_README = b"README from the sources used on retry"
REBUILT_BINARY = b"executable built for the second attempt"
VERSION = "1.2.3"
INVENTORY = (
    "hoimin",
    "README.md",
    "LICENSE",
    "vendor/ruff_python_parser/LICENSE",
    "licenses/zstandard.txt",
)


class File(TypedDict):
    kind: str
    data: NotRequired[list[int]]


class Archive(TypedDict):
    platform: str
    valid_version: bool
    has_license: bool
    close_ok: bool
    prior: File


class CopyPlan(TypedDict):
    order: list[str]
    sources: dict[str, File]
    fail_after: dict[str, int]
    copy_changes: NotRequired[dict[str, list[int]]]


class Retry(CopyPlan):
    has_binary: bool
    has_license: bool
    expected: dict[str, object]


class Validation(TypedDict):
    name: str
    payload: list[int]
    expected: dict[str, object]


class StagedCopy(TypedDict):
    expected: dict[str, object]
    retry_expected: dict[str, object]


class Fixture(CopyPlan):
    schema: int
    mode: str
    id: str
    archive: Archive
    wheel_directory: bool
    prior_wheels: dict[str, File]
    expected: dict[str, object]
    retry: NotRequired[Retry]
    validation: NotRequired[Validation]
    staged_copy: NotRequired[StagedCopy]


class RecoveryFixture(TypedDict):
    cut: Literal["during-copy", "before-replace", "after-replace"]
    copy_count: NotRequired[int]
    retry_selected: bool
    after_exit: dict[str, object]
    after_retry: dict[str, object]


class WheelOpenFixture(TypedDict):
    schema: int
    wheel_open: str
    source: list[int]
    prior: list[int]
    peer: list[int]
    retry_source: list[int]
    after_failure: dict[str, object]
    after_retry: dict[str, object]


class TransferError(OSError):
    """A transfer error after opening the source and destination."""


def inject_transfer_failures(mocks: ExitStack, fail_after: dict[str, int]) -> None:
    # Copyfile opens and closes the real files. Use buffered transfers so the
    # fault has the same position on each host.
    transfer = shutil.copyfileobj

    def transfer_with_error(
        source: BinaryIO, target: BinaryIO, length: int = 0
    ) -> None:
        count = fail_after.get(Path(source.name).name)
        if count is None:
            transfer(source, target, length)
            return
        target.write(source.read(count))
        raise TransferError

    for flag in (
        "_HAS_FCOPYFILE",
        "_USE_CP_COPY_FILE_RANGE",
        "_USE_CP_SENDFILE",
        "_WINDOWS",
    ):
        mocks.enter_context(patch.object(shutil, flag, new=False, create=True))
    mocks.enter_context(
        patch.object(
            shutil, "copyfileobj", autospec=True, side_effect=transfer_with_error
        )
    )


class ArchiveCloseError(OSError):
    """A ZIP close error reported after writing the central directory."""


def wheel_stage_rows() -> Iterator[Fixture]:
    rows = map(json.loads, WHEEL_STAGE_CORPUS.read_text(encoding="utf-8").splitlines())
    yield from (cast("Fixture", row) for row in rows if "wheel_open" not in row)


def wheel_open_rows() -> list[object]:
    rows = map(json.loads, WHEEL_STAGE_CORPUS.read_text(encoding="utf-8").splitlines())
    return [pytest.param(row, id=row["id"]) for row in rows if "wheel_open" in row]


def materialize(path: Path, entry: File) -> None:
    match entry["kind"]:
        case "absent":
            return
        case "directory":
            path.mkdir()
        case "bytes":
            path.write_bytes(bytes(entry["data"]))
        case unexpected:
            raise AssertionError(unexpected)


def observe_file(path: Path) -> File:
    if path.is_dir():
        return {"kind": "directory"}
    if path.is_file():
        return {"kind": "bytes", "data": list(path.read_bytes())}
    return {"kind": "absent"}


@dataclass
class StageReplay:
    root: Path
    fixture: Fixture
    directory: Path = field(init=False)
    wheels: Path = field(init=False)
    archive_path: Path = field(init=False)
    archive_at_scan: bytes | None = field(default=None, init=False)
    attempted: list[str] = field(default_factory=list, init=False)
    scanned: bool = field(default=False, init=False)
    plan: CopyPlan = field(init=False)
    close_ok: bool = field(init=False)

    def __post_init__(self) -> None:
        archive = self.fixture["archive"]
        self.plan = self.fixture
        self.close_ok = archive["close_ok"]
        self.directory = self.root / "dist"
        self.wheels = self.root / "target/wheels"
        extension = "zip" if archive["platform"].startswith("windows") else "tar.gz"
        version = VERSION if archive["valid_version"] else "invalid"
        self.archive_path = (
            self.directory / f"hoimin-v{version}-{archive['platform']}.{extension}"
        )
        for name in INVENTORY:
            if name != "LICENSE" or archive["has_license"]:
                source = self.root / name
                source.parent.mkdir(parents=True, exist_ok=True)
                source.write_bytes(name.encode())
        self.directory.mkdir()
        if archive["prior"]["kind"] == "previous":
            self.archive_path.write_bytes(PREVIOUS)
        for name, entry in self.fixture["prior_wheels"].items():
            materialize(self.directory / name, entry)
        if self.fixture["wheel_directory"]:
            self.wheels.mkdir(parents=True)
            (self.wheels / "notes.txt").write_bytes(b"not a candidate")
            (self.wheels / "nested").mkdir()
            (self.wheels / "nested/nested.whl").write_bytes(b"not a direct child")
            self.prepare_sources()

    def prepare_sources(self) -> None:
        for name, entry in self.plan["sources"].items():
            source = self.wheels / name
            if entry["kind"] == "absent":
                source.write_bytes(b"removed after listing")
            else:
                materialize(source, entry)

    def prepare_retry(self, retry: Retry) -> None:
        for name in self.plan["sources"]:
            source = self.wheels / name
            if source.is_dir():
                source.rmdir()
            else:
                source.unlink(missing_ok=True)
        self.plan = retry
        self.close_ok = True
        self.wheels.mkdir(parents=True, exist_ok=True)
        self.prepare_sources()
        (self.root / "README.md").write_bytes(REBUILT_README)
        license_file = self.root / "LICENSE"
        if retry["has_license"]:
            license_file.write_bytes(b"LICENSE")
        else:
            license_file.unlink(missing_ok=True)
        binary = self.root / "hoimin"
        if retry["has_binary"]:
            binary.write_bytes(REBUILT_BINARY)
        else:
            binary.unlink(missing_ok=True)

    def observe_calls(self, mocks: ExitStack) -> None:
        glob = Path.glob
        open_source = release.open_release_file
        stage = release.stage_wheel

        def ordered_glob(path: Path, pattern: str) -> Iterator[Path]:
            assert path == self.wheels
            assert pattern == "*.whl"
            assert not self.scanned
            self.scanned = True
            self.archive_at_scan = self.archive_path.read_bytes()
            matched = {item.name: item for item in glob(path, pattern)}
            assert matched.keys() == set(self.plan["order"])
            # The order is a fixture input because the filesystem does not promise one.
            return iter(matched[name] for name in self.plan["order"])

        def stage_wheel(source: Path, target: Path, candidate: Path) -> None:
            assert self.scanned
            assert source.parent == self.wheels
            self.attempted.append(source.name)
            if self.plan["sources"][source.name]["kind"] == "absent":
                source.unlink()
            stage(source, target, candidate)

        def open_wheel(source: Path) -> AbstractContextManager[BinaryIO]:
            assert source.parent == self.wheels
            changes = self.plan.get("copy_changes", {})
            if source.name in changes:
                source.write_bytes(bytes(changes[source.name]))
            return open_source(source)

        mocks.enter_context(
            patch.object(Path, "glob", autospec=True, side_effect=ordered_glob)
        )
        mocks.enter_context(
            patch.object(release, "open_release_file", side_effect=open_wheel)
        )
        mocks.enter_context(
            patch.object(release, "stage_wheel", autospec=True, side_effect=stage_wheel)
        )

    def inject_errors(self, mocks: ExitStack) -> None:
        if not self.close_ok:
            close_zip = zipfile.ZipFile.close

            def close_with_error(archive: zipfile.ZipFile) -> None:
                was_open = archive.fp is not None
                close_zip(archive)
                if was_open:
                    raise ArchiveCloseError

            mocks.enter_context(
                patch.object(
                    zipfile.ZipFile,
                    "close",
                    autospec=True,
                    side_effect=close_with_error,
                )
            )

        if self.plan["fail_after"]:
            inject_transfer_failures(mocks, self.plan["fail_after"])

    def execute(self) -> str:
        archive = self.fixture["archive"]
        version = VERSION if archive["valid_version"] else "invalid"
        self.attempted.clear()
        self.scanned = False
        self.archive_at_scan = None
        with ExitStack() as mocks:
            mocks.enter_context(
                patch.object(
                    sys,
                    "argv",
                    new=[
                        "release.py",
                        "--root",
                        str(self.root),
                        "package",
                        "--binary",
                        str(self.root / "hoimin"),
                        "--platform",
                        archive["platform"],
                        "--version",
                        version,
                        "--directory",
                        str(self.directory),
                    ],
                )
            )
            self.observe_calls(mocks)
            self.inject_errors(mocks)
            try:
                release.main()
            except (OSError, ValueError) as error:
                return self.classify(error)
        return "ok"

    def classify(self, error: OSError | ValueError) -> str:
        if not self.scanned:
            if isinstance(error, ArchiveCloseError):
                return "archive_failed"
            if isinstance(error, ValueError) and error.args == (
                "invalid release version: 'invalid'",
            ):
                return "archive_failed"
            if isinstance(error, FileNotFoundError) and error.filename in {
                str(self.root / "LICENSE"),
                str(self.root / "hoimin"),
            }:
                return "archive_failed"
            raise error
        return self.classify_copy_error(error)

    def classify_copy_error(self, error: OSError | ValueError) -> str:
        name = self.attempted[-1]
        source = self.wheels / name
        if isinstance(error, TransferError):
            return f"transfer_error:{name}"
        if isinstance(error, ValueError) and error.args == (
            f"wheel content changed during staging: {name}",
        ):
            return f"content_changed:{name}"
        if isinstance(error, FileNotFoundError) and error.filename == str(source):
            return f"missing_source:{name}"
        reported = error.__cause__ if isinstance(error, FileNotFoundError) else error
        if isinstance(reported, (IsADirectoryError, PermissionError, FileExistsError)):
            if reported.filename == str(source) and source.is_dir():
                return f"source_directory:{name}"
            target = self.directory / name
            error_paths = (reported.filename, reported.filename2)
            if str(target) in error_paths and target.is_dir():
                return f"destination_directory:{name}"
        raise error

    def observe_archive(self) -> dict[str, object]:
        if not self.archive_path.exists():
            return {"kind": "absent"}
        if self.archive_path.is_dir():
            return {"kind": "directory"}
        data = self.archive_path.read_bytes()
        if data == PREVIOUS:
            return {"kind": "previous"}
        if self.archive_path.suffix == ".zip":
            with zipfile.ZipFile(self.archive_path) as archive:
                members = archive.namelist()
                assert tuple(members) == ("hoimin.exe", *INVENTORY[1:])[: len(members)]
                assert archive.testzip() is None
            return {"kind": "zip", "members": len(members), "sealed": True}
        raw = gzip.decompress(data)
        if not raw:
            return {"kind": "tar.gz", "members": 0, "sealed": False}
        with tarfile.open(self.archive_path) as archive:
            entries = archive.getmembers()
            assert tuple(entry.name for entry in entries) == INVENTORY[: len(entries)]
            last = entries[-1]
            end = last.offset_data + ((last.size + 511) // 512) * 512
        return {
            "kind": "tar.gz",
            "members": len(entries),
            "sealed": raw[end:].startswith(bytes(1024)),
        }

    def observe_outputs(self) -> dict[str, File]:
        names = set(self.fixture["prior_wheels"])
        names.update(
            path.name for path in self.directory.iterdir() if path != self.archive_path
        )
        return {name: observe_file(self.directory / name) for name in names}

    def observe(self, result: str) -> dict[str, object]:
        if self.scanned:
            assert self.archive_at_scan == self.archive_path.read_bytes()
        return {
            "result": result,
            "scanned": self.scanned,
            "archive": self.observe_archive(),
            "attempted": self.attempted.copy(),
            "wheel_outputs": self.observe_outputs(),
        }

    def archive_bytes(self) -> bytes | None:
        return self.archive_path.read_bytes() if self.archive_path.is_file() else None

    def verify_retry_archive(self, retry: Retry, previous: bytes | None) -> None:
        if retry["expected"]["result"] == "archive_failed":
            assert self.archive_bytes() == previous
        elif self.archive_path.suffix == ".zip":
            with zipfile.ZipFile(self.archive_path) as archive:
                assert archive.read("hoimin.exe") == REBUILT_BINARY
                assert archive.read("README.md") == REBUILT_README
        else:
            with tarfile.open(self.archive_path) as archive:
                for name, content in (
                    ("hoimin", REBUILT_BINARY),
                    ("README.md", REBUILT_README),
                ):
                    stream = archive.extractfile(name)
                    assert stream is not None
                    with stream:
                        assert stream.read() == content


def classify_validation(error: ValueError) -> dict[str, object]:
    message = str(error)
    if message.startswith("expected exactly one wheel for "):
        platform = message.removeprefix("expected exactly one wheel for ").split(
            ",", 1
        )[0]
        return {"kind": "wheel_count", "platform": platform}
    if message.startswith("unexpected release assets:"):
        return {"kind": "inventory"}
    if message == "SBOM metadata/artifact mismatch":
        return {"kind": "report_binding"}
    if message.startswith("empty or non-file release asset:"):
        return {"kind": "empty_asset"}
    raise error


def validate_staged_release(
    replay: StageReplay,
    result: str,
    validation: Validation,
) -> dict[str, object]:
    if result != "ok":
        return {"kind": "skipped"}

    reference = replay.root / "reported-release"
    reference.mkdir()
    assets = release_assets(reference)
    shutil.copyfile(replay.archive_path, assets[1])
    assets[4].unlink()
    assets[4] = reference / validation["name"]
    assets[4].write_bytes(bytes(validation["payload"]))
    # Supply the other platform outputs and the reports. Keep Linux outputs
    # exactly as staged, even if no Linux wheel was copied on the last call.
    for asset in [assets[0], assets[2], assets[3], assets[5], *attach_sboms(assets)]:
        destination = replay.directory / asset.name
        assert not destination.exists()
        shutil.copyfile(asset, destination)

    manifest = replay.directory / "SHA256SUMS"
    manifest.write_bytes(PREVIOUS)

    def snapshot() -> dict[str, File]:
        return {
            path.name: observe_file(path)
            for path in replay.directory.iterdir()
            if path != manifest
        }

    before = snapshot()
    try:
        release.checksums(replay.directory, VERSION, COMMIT)
    except ValueError as error:
        assert manifest.read_bytes() == PREVIOUS
        return classify_validation(error)
    except (IsADirectoryError, PermissionError) as error:
        if error.filename is None:
            raise
        path = Path(error.filename)
        if (
            path.parent != replay.directory
            or path.suffix != ".whl"
            or not path.is_dir()
        ):
            raise
        assert manifest.read_bytes() == PREVIOUS
        return {"kind": "wheel_io", "name": path.name}
    finally:
        assert snapshot() == before

    names = sorted(before)
    expected = []
    for name in names:
        payload = bytes(before[name]["data"])
        expected.append(f"{hashlib.sha256(payload).hexdigest()}  {name}\n")
    assert manifest.read_bytes() == "".join(expected).encode()
    return {"kind": "manifest", "names": names}


@pytest.mark.parametrize(
    "fixture", [pytest.param(row, id=row["id"]) for row in wheel_stage_rows()]
)
def test_release_cli_wheel_stage_matches_lean(tmp_path: Path, fixture: Fixture) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    replay = StageReplay(tmp_path, fixture)
    result = replay.execute()
    assert replay.observe(result) == fixture["expected"]
    if "retry" in fixture:
        retry = fixture["retry"]
        previous = replay.archive_bytes()
        replay.prepare_retry(retry)
        result = replay.execute()
        assert replay.observe(result) == retry["expected"]
        replay.verify_retry_archive(retry, previous)
    if "validation" in fixture:
        validation = fixture["validation"]
        assert (
            validate_staged_release(replay, result, validation)
            == validation["expected"]
        )


def test_failed_transfer_leaves_nothing_for_sbom_finalization_after_empty_retry(
    tmp_path: Path,
) -> None:
    fixture = next(
        row
        for row in wheel_stage_rows()
        if row["id"] == "sole_partial_wheel_is_rejected_by_its_report"
    )
    replay = StageReplay(tmp_path, fixture)
    (name,) = fixture["order"]
    source = replay.wheels / name
    write_wheel(source)
    assert wheel_metadata(source).license_expression == "Elastic-2.0"
    assert replay.execute() == f"transfer_error:{name}"
    wheel = replay.directory / name
    assert not wheel.exists()

    replay.prepare_retry(fixture["retry"])
    result = replay.execute()
    assert result == "ok"
    assert replay.attempted == []
    assert not wheel.exists()

    platform = fixture["archive"]["platform"]
    graph_root = tmp_path / "sbom-source"
    source_tree(graph_root)
    raw = capture_file(graph_root, sbom.TARGETS[platform])
    finalized = command(
        sys.executable,
        "-m",
        "tools.sbom",
        "--root",
        str(graph_root),
        "--raw",
        str(raw),
        "--directory",
        str(replay.directory),
        "--platform",
        platform,
        "--kind",
        "wheel",
        "--version",
        VERSION,
        "--commit",
        COMMIT,
        cwd=ROOT,
    )
    assert finalized.returncode != 0
    assert "expected one wheel in platform artifact directory" in finalized.stderr
    report = replay.directory / sbom.filename(VERSION, platform, "wheel")
    assert not report.exists()


@pytest.mark.parametrize(
    "fixture",
    [
        pytest.param(row, id=row["id"])
        for row in wheel_stage_rows()
        if "staged_copy" in row
    ],
)
def test_staged_wheel_copy_installs_only_successful_transfers(
    tmp_path: Path, fixture: Fixture
) -> None:
    replay = StageReplay(tmp_path, fixture)
    expected = fixture["staged_copy"]

    result = replay.execute()

    assert replay.observe(result) == expected["expected"]

    replay.plan = {
        "order": fixture["order"],
        "sources": fixture["sources"],
        "fail_after": {},
    }
    result = replay.execute()

    assert replay.observe(result) == expected["retry_expected"]


def test_wheel_staging_rejects_a_pipe_before_fingerprinting(tmp_path: Path) -> None:
    if not hasattr(os, "mkfifo"):
        pytest.skip("named pipes require POSIX mkfifo")
    source = tmp_path / "input.whl"
    destination = tmp_path / "published.whl"
    os.mkfifo(source)
    destination.write_bytes(b"previous wheel")

    with (
        patch.object(release, "fingerprint_file", autospec=True) as fingerprint,
        pytest.raises(shutil.SpecialFileError, match="named pipe"),
    ):
        release.stage_wheel(source, destination, tmp_path / "draft.whl")

    fingerprint.assert_not_called()
    assert destination.read_bytes() == b"previous wheel"


@pytest.mark.parametrize("fixture", wheel_open_rows())
def test_wheel_staging_rejects_unsafe_open(
    tmp_path: Path, fixture: WheelOpenFixture
) -> None:
    assert fixture["schema"] == 1
    event = fixture["wheel_open"]
    if event != "occupied_candidate" and not hasattr(os, "mkfifo"):
        pytest.skip("named pipes require mkfifo")
    source_dir = tmp_path / "wheels"
    directory = tmp_path / "dist"
    for path in (source_dir, directory):
        path.mkdir()
    source = source_dir / "wheel.whl"
    source.write_bytes(bytes(fixture["source"]))
    published = directory / source.name
    published.write_bytes(bytes(fixture["prior"]))
    peer = tmp_path / "unrelated"
    peer.write_bytes(bytes(fixture["peer"]))
    retry = tmp_path / "fresh.whl"
    retry.write_bytes(bytes(fixture["retry_source"]))
    script = """\
import builtins
import json
import os
import sys
from pathlib import Path
from unittest.mock import patch

from tools import release

source, published, peer, retry = map(Path, sys.argv[1:5])
event = sys.argv[5]
stage = published.parent / release.WHEEL_STAGE
candidate = stage / release.WHEEL_DRAFT
stat = Path.stat
open_file = builtins.open
fingerprint = release.fingerprint_file
probed = False

def substitute_fifo(path):
    path.unlink()
    os.mkfifo(path)

def stat_and_replace(path, **kwargs):
    result = stat(path, **kwargs)
    if event == "probe_source" and path == source:
        Path.stat = stat
        substitute_fifo(path)
    return result

def open_and_replace(file, mode="r", *args, **kwargs):
    if event == "copy_source" and probed and file == source and mode == "rb":
        substitute_fifo(source)
    return open_file(file, mode, *args, **kwargs)

def observe_fingerprint(path):
    global probed
    if event == "readback" and path == candidate:
        substitute_fifo(path)
    result = fingerprint(path)
    if path == source:
        probed = True
        if event == "occupied_candidate":
            os.link(peer, candidate)
    return result

def observe(result):
    assert not stage.exists()
    print(json.dumps({
        "result": result,
        "published": {"kind": "bytes", "data": list(published.read_bytes())},
        "peer": list(peer.read_bytes()),
    }))

with (
    patch.object(Path, "stat", stat_and_replace),
    patch.object(builtins, "open", open_and_replace),
    patch.object(release, "fingerprint_file", observe_fingerprint),
):
    try:
        release.stage_wheels(source.parent, published.parent)
    except FileExistsError:
        observe("occupied_candidate")
    except release.NonRegularReleaseFileError:
        observe("nonregular")
    else:
        raise AssertionError("unsafe wheel stage unexpectedly accepted")

source.unlink()
source.write_bytes(retry.read_bytes())
release.stage_wheels(source.parent, published.parent)
observe("installed")
"""
    completed = subprocess.run(  # noqa: S603 -- Fixed script and fixture paths.
        [
            sys.executable,
            "-c",
            script,
            str(source),
            str(published),
            str(peer),
            str(retry),
            event,
        ],
        cwd=ROOT,
        capture_output=True,
        text=True,
        check=False,
        timeout=4,
    )
    assert completed.returncode == 0, completed.stderr
    assert list(map(json.loads, completed.stdout.splitlines())) == [
        fixture["after_failure"],
        fixture["after_retry"],
    ]


def recovery_rows() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/release-wheel-recovery.jsonl"
    rows = map(json.loads, corpus.read_text(encoding="utf-8").splitlines())
    return [pytest.param(row, id=row["id"]) for row in rows]


def observe_wheel_recovery(
    published: Path, payloads: dict[str, bytes]
) -> dict[str, object]:
    actual = published.read_bytes()
    observed = next(label for label, payload in payloads.items() if actual == payload)
    directory = published.parent / release.WHEEL_STAGE
    stage: dict[str, object] = {"kind": "absent"}
    if directory.exists():
        marker = directory / release.WHEEL_STAGE_MARKER
        candidate = directory / release.WHEEL_DRAFT
        assert marker.read_bytes() == b""
        if candidate.exists():
            assert set(directory.iterdir()) == {marker, candidate}
            data = candidate.read_bytes()
            first = payloads["first"]
            assert data == first[: len(data)]
            stage = {"kind": "draft", "complete": data == first}
            if data != first:
                stage["count"] = len(data)
        else:
            assert set(directory.iterdir()) == {marker}
            stage = {"kind": "marked"}
    return {"published": observed, "stage": stage}


@pytest.mark.parametrize("fixture", recovery_rows())
def test_package_wheel_process_exit_matches_lean(
    tmp_path: Path, fixture: RecoveryFixture
) -> None:
    root = tmp_path / "checkout"
    for name in INVENTORY:
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(name.encode())
    directory = tmp_path / "dist"
    directory.mkdir()
    assets = release_assets(directory)
    published = assets[4]
    write_wheel(published)
    source = root / "target/wheels" / published.name
    source.parent.mkdir(parents=True)
    shutil.copyfile(published, source)
    with zipfile.ZipFile(source, "a") as wheel:
        wheel.comment = b"first build"
    payloads = {"prior": published.read_bytes(), "first": source.read_bytes()}
    arguments = (
        "package",
        "--binary",
        str(root / "hoimin"),
        "--platform",
        "linux-x86_64",
        "--version",
        VERSION,
        "--directory",
        str(directory),
    )
    crashed = command(
        sys.executable,
        "-c",
        """\
import os
import shutil
import sys
from pathlib import Path
from unittest.mock import patch

from tools import release

cut, count, *arguments = sys.argv[1:]
copyfileobj = shutil.copyfileobj
replace = Path.replace

def copy_or_exit(source, target, length=0):
    if cut == "during-copy" and Path(target.name).name == release.WHEEL_DRAFT:
        target.write(source.read(int(count)))
        target.flush()
        os._exit(74)
    copyfileobj(source, target, length)

def replace_or_exit(draft, target):
    if target.suffix != ".whl":
        return replace(draft, target)
    if cut == "after-replace":
        replace(draft, target)
    os._exit(74)

sys.argv[1:] = arguments
with patch.object(shutil, "copyfileobj", side_effect=copy_or_exit):
    with patch.object(Path, "replace", autospec=True, side_effect=replace_or_exit):
        release.main()
""",
        fixture["cut"],
        str(fixture.get("copy_count", 0)),
        "--root",
        str(root),
        *arguments,
        cwd=ROOT,
    )
    assert crashed.returncode == 74, crashed.stderr
    assert observe_wheel_recovery(published, payloads) == fixture["after_exit"]

    if fixture["retry_selected"]:
        with zipfile.ZipFile(source, "a") as wheel:
            wheel.comment = b"retry build"
        payloads["retry"] = source.read_bytes()
    else:
        source.unlink()
    retried = run_release(root, *arguments)
    assert retried.returncode == 0, retried.stderr
    assets += attach_sboms(assets)
    manifest = release.checksums(directory, VERSION, COMMIT)

    assert observe_wheel_recovery(published, payloads) == fixture["after_retry"]
    assert (directory / "SHA256SUMS").read_bytes() == manifest
    assert set(directory.iterdir()) == {*assets, directory / "SHA256SUMS"}
