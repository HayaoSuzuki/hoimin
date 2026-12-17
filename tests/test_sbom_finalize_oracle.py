from __future__ import annotations

import json
import os
import sys
import tempfile
from collections.abc import Generator
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
from contextvars import ContextVar
from dataclasses import dataclass, field
from pathlib import Path
from threading import Condition
from typing import Literal, NotRequired, TypedDict
from unittest.mock import patch

import pytest
from sbom_fixtures import COMMIT, capture_file, source_tree
from test_release import command
from test_release_checksum_oracle import release_files

from tools import release, release_staging, sbom
from tools.directory_lock import stage_lock

ROOT = Path(__file__).resolve().parents[1]
PLATFORM = "linux-x86_64"
TARGET = "x86_64-unknown-linux-gnu"
VERSION = "1.2.3"
KIND = "standalone"
ORIGINAL = b"previous SBOM publication\n"


class Event(TypedDict):
    caller: str
    action: str


class Fixture(TypedDict):
    schema: int
    mode: str
    id: str
    layout: Literal["shared", "private"]
    events: list[Event]
    expected: dict[str, object]


class RecoveryFixture(TypedDict):
    cut: Literal["during-write", "before-replace", "after-replace"]
    write_count: NotRequired[int]
    after_exit: dict[str, object]
    after_retry: dict[str, object]


class FinalizeIOError(OSError):
    """A scripted file-operation failure."""


def cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/sbom-finalize.jsonl"
    rows = [
        json.loads(line) for line in corpus.read_text(encoding="utf-8").splitlines()
    ]
    return [
        pytest.param(row, id=row["id"]) for row in rows if row["layout"] == "private"
    ]


def document_at(path: Path) -> str:
    if not path.exists():
        return "absent"
    content = path.read_bytes()
    if content == ORIGINAL:
        return "original"
    if content == b"{":
        return "prefix"
    data = json.loads(content)
    metadata = sbom.properties(data["metadata"]["properties"])
    actor = {"artifact-a.tar.gz": "a", "artifact-b.tar.gz": "b"}[
        metadata["hoimin:artifact:name"]
    ]
    validity = "valid" if data["bomFormat"] == "CycloneDX" else "invalid"
    return f"{validity}_{actor}"


@dataclass
class Replay:
    events: list[Event]
    output: Path
    caller: ContextVar[str] = field(default_factory=lambda: ContextVar("sbom-caller"))
    changed: Condition = field(default_factory=Condition)
    cursor: int = 0
    checked: dict[str, str] = field(default_factory=dict)
    moved: dict[str, str] = field(default_factory=dict)
    candidates: dict[str, Path] = field(default_factory=dict)

    def candidate_document(self, who: str) -> str:
        candidate = self.candidates.get(who)
        return document_at(candidate) if candidate is not None else "absent"

    def is_turn(self) -> bool:
        return self.cursor == len(self.events) or (
            self.events[self.cursor]["caller"] == self.caller.get()
        )

    @contextmanager
    def operation(self, kind: str) -> Generator[str]:
        with self.changed:
            assert self.changed.wait_for(self.is_turn, timeout=10), (
                self.caller.get(),
                kind,
                self.events[self.cursor :],
            )
            assert self.cursor < len(self.events), (self.caller.get(), kind)
            action = self.events[self.cursor]["action"]
            assert action.split("_", 1)[0] == kind, (kind, self.events[self.cursor])
            try:
                yield action
            finally:
                self.cursor += 1
                self.changed.notify_all()

    def instrument(self, mocks: ExitStack) -> None:
        write = Path.write_text
        validate = sbom.validate
        replace = Path.replace
        clear_staged_files = release_staging.clear_staged_files

        def write_candidate(path: Path, data: str, *, encoding: str) -> int:
            assert path != self.output
            assert path.parent.parent == self.output.parent
            with self.operation("write") as action:
                self.candidates[self.caller.get()] = path
                match action:
                    case "write_refused":
                        msg = "write_failed"
                        raise FinalizeIOError(msg)
                    case "write_prefix":
                        write(path, data[:1], encoding=encoding)
                        msg = "write_failed"
                        raise FinalizeIOError(msg)
                    case "write_invalid":
                        broken = json.loads(data)
                        broken["bomFormat"] = "invalid fixture format"
                        return write(path, json.dumps(broken), encoding=encoding)
                    case _:
                        assert action == "write_valid"
                        return write(path, data, encoding=encoding)

        def validate_candidate(path: Path, asset: Path, *identity: str) -> None:
            assert path == self.candidates[self.caller.get()]
            with self.operation("validate"):
                validate(path, asset, *identity)
                self.checked[self.caller.get()] = document_at(path)

        def replace_candidate(path: Path, target: Path) -> Path:
            assert path == self.candidates[self.caller.get()]
            assert target == self.output
            with self.operation("replace") as action:
                if action == "replace_refused":
                    msg = "rename_failed"
                    raise FinalizeIOError(msg)
                published = replace(path, target)
                self.moved[self.caller.get()] = document_at(published)
                return published

        def unlink_candidate(directory: Path, filenames: tuple[str, ...]) -> None:
            (filename,) = filenames
            assert directory / filename == self.candidates[self.caller.get()]
            with self.operation("unlink") as action:
                if action == "unlink_refused":
                    msg = "cleanup_failed"
                    raise FinalizeIOError(msg)
                clear_staged_files(directory, filenames)

        mocks.enter_context(
            patch.object(Path, "write_text", autospec=True, side_effect=write_candidate)
        )
        mocks.enter_context(
            patch.object(
                sbom, "validate", autospec=True, side_effect=validate_candidate
            )
        )
        mocks.enter_context(
            patch.object(Path, "replace", autospec=True, side_effect=replace_candidate)
        )
        mocks.enter_context(
            patch.object(
                release_staging,
                "clear_staged_files",
                autospec=True,
                side_effect=unlink_candidate,
            )
        )

    def classify(self, error: OSError | ValueError) -> str:
        candidate = self.candidates[self.caller.get()]
        if isinstance(error, FinalizeIOError):
            return str(error)
        if isinstance(error, FileNotFoundError) and error.filename == str(candidate):
            return "missing_candidate"
        if str(error) == "SBOM metadata/artifact mismatch":
            return "other_artifact"
        if isinstance(error, json.JSONDecodeError) or str(error).startswith(
            f"invalid SBOM {candidate.name}:"
        ):
            return "invalid_document"
        raise error

    def finalize(self, who: str, raw: Path, asset: Path) -> dict[str, str]:
        token = self.caller.set(who)
        try:
            result = sbom.finalize(
                raw.parent, raw, asset, PLATFORM, KIND, VERSION, COMMIT
            )
        except (OSError, ValueError) as error:
            return {"result": self.classify(error)}
        finally:
            self.caller.reset(token)
        assert result == self.output
        return {
            "result": "published",
            "checked": self.checked[who],
            "moved": self.moved[who],
        }


@pytest.mark.parametrize("fixture", cases())
def test_finalize_schedule_matches_lean(fixture: Fixture, tmp_path: Path) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    assert fixture["layout"] == "private"
    root = tmp_path.resolve()
    source_tree(root)
    raw = capture_file(root, TARGET)
    output = root / sbom.filename(VERSION, PLATFORM, KIND)
    output.write_bytes(ORIGINAL)
    assets = {caller: root / f"artifact-{caller}.tar.gz" for caller in ("a", "b")}
    for caller, asset in assets.items():
        asset.write_bytes(f"artifact {caller}".encode())

    replay = Replay(fixture["events"], output)
    with ExitStack() as mocks, ThreadPoolExecutor(max_workers=2) as pool:
        replay.instrument(mocks)
        started = {event["caller"] for event in fixture["events"]}
        calls = {
            who: pool.submit(replay.finalize, who, raw, assets[who]) for who in started
        }
        results: dict[str, object] = {
            who: calls[who].result(timeout=20)
            if who in calls
            else {"result": "not_started"}
            for who in assets
        }
    assert replay.cursor == len(fixture["events"])
    results |= {
        "candidate_a": replay.candidate_document("a"),
        "candidate_b": replay.candidate_document("b"),
        "published": document_at(output),
    }
    assert results == fixture["expected"]
    assert len(set(replay.candidates.values())) == len(started)


def test_live_finalizer_holds_its_stage_across_processes(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    source_tree(tmp_path)
    raw = capture_file(tmp_path, TARGET)
    asset = tmp_path / "archive.tar.gz"
    asset.write_bytes(b"archive")
    owner_temp = tmp_path / "owner-temp"
    contender_temp = tmp_path / "contender-temp"
    owner_temp.mkdir()
    contender_temp.mkdir()
    monkeypatch.setattr(tempfile, "tempdir", str(owner_temp))
    for variable in ("TMPDIR", "TEMP", "TMP"):
        monkeypatch.setenv(variable, str(contender_temp))
    write = Path.write_text

    def check_lease(path: Path, data: str, *, encoding: str) -> int:
        assert path.parent.name.startswith(".release-sbom-")
        contender = command(
            sys.executable,
            "-c",
            """\
import sys
from pathlib import Path
from tools.directory_lock import stage_lock

try:
    with stage_lock(Path(sys.argv[1]), blocking=False):
        pass
except BlockingIOError:
    sys.exit(17)
""",
            str(path.parent),
            cwd=ROOT,
        )
        assert contender.returncode == 17, contender.stderr
        return write(path, data, encoding=encoding)

    with patch.object(Path, "write_text", autospec=True, side_effect=check_lease):
        output = sbom.finalize(tmp_path, raw, asset, PLATFORM, KIND, VERSION, COMMIT)

    assert output.is_file()


def test_waiter_retries_if_its_stage_was_recreated(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    fcntl = pytest.importorskip("fcntl")
    if not hasattr(fcntl, "flock"):
        pytest.skip("fcntl.flock is unavailable")
    stage = tmp_path / ".release-sbom-test"
    stage.mkdir()
    original = stage.stat()
    acquired: list[os.stat_result] = []
    flock = fcntl.flock

    def replace_before_lock(descriptor: int, operation: int) -> None:
        if not acquired:
            stage.rmdir()
            stage.mkdir()
        flock(descriptor, operation)
        acquired.append(os.fstat(descriptor))

    monkeypatch.setattr(fcntl, "flock", replace_before_lock)
    with stage_lock(stage):
        assert len(acquired) == 2
        assert os.path.samestat(acquired[0], original)
        assert os.path.samestat(acquired[1], stage.stat())
        assert not os.path.samestat(acquired[0], acquired[1])


def recovery_cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/sbom-finalize-recovery.jsonl"
    rows = map(json.loads, corpus.read_text(encoding="utf-8").splitlines())
    return [pytest.param(row, id=row["id"]) for row in rows]


def observe_recovery(
    output: Path, asset: Path, digests: dict[str, str]
) -> dict[str, object]:
    data = output.read_bytes()
    report = "prior"
    if data != ORIGINAL:
        props = sbom.properties(json.loads(data)["metadata"]["properties"])
        report = digests[props["hoimin:artifact:sha256"]]
        sbom.validate(output, asset, PLATFORM, KIND, VERSION, COMMIT)
    hidden = [entry for entry in output.parent.iterdir() if entry.name.startswith(".")]
    stage: dict[str, object] = {"kind": "absent"}
    if hidden:
        (entry,) = hidden
        marker = entry / sbom.SBOM_STAGE_MARKER
        candidate = entry / output.name
        assert marker.read_bytes() == b""
        if not candidate.exists():
            assert set(entry.iterdir()) == {marker}
            stage = {"kind": "marked"}
        else:
            assert set(entry.iterdir()) == {marker, candidate}
            draft = candidate.read_bytes()
            if draft == b"{":
                stage = {"kind": "partial", "count": len(draft)}
            else:
                sbom.validate(candidate, asset, PLATFORM, KIND, VERSION, COMMIT)
                stage = {"kind": "complete"}
    return {"report": report, "stage": stage}


@pytest.mark.parametrize("fixture", recovery_cases())
def test_sbom_process_exit_matches_lean(
    tmp_path: Path, fixture: RecoveryFixture
) -> None:
    root = tmp_path / "checkout"
    root.mkdir()
    source_tree(root)
    raw = capture_file(root, TARGET)
    directory = tmp_path / "dist"
    files = release_files(directory)
    asset = directory / f"hoimin-v{VERSION}-{PLATFORM}.tar.gz"
    output = directory / sbom.filename(VERSION, PLATFORM, KIND)
    output.write_bytes(ORIGINAL)
    digests = {sbom.digest(asset): "first"}
    crashed = command(
        sys.executable,
        "-c",
        """\
import os
import sys
from pathlib import Path
from unittest.mock import patch

from tools import sbom

root, raw, asset, platform, kind, version, commit, cut, count = sys.argv[1:]
write = Path.write_text
replace = Path.replace

def write_or_exit(path, data, **kwargs):
    if cut == "during-write":
        write(path, data[:int(count)], **kwargs)
        os._exit(74)
    return write(path, data, **kwargs)

def replace_or_exit(candidate, destination):
    if cut == "after-replace":
        replace(candidate, destination)
    os._exit(74)

with patch.object(Path, "write_text", autospec=True, side_effect=write_or_exit):
    with patch.object(Path, "replace", autospec=True, side_effect=replace_or_exit):
        sbom.finalize(
            Path(root), Path(raw), Path(asset), platform, kind, version, commit
        )
""",
        str(root),
        str(raw),
        str(asset),
        PLATFORM,
        KIND,
        VERSION,
        COMMIT,
        fixture["cut"],
        str(fixture.get("write_count", 0)),
        cwd=ROOT,
    )
    assert crashed.returncode == 74, crashed.stderr
    assert observe_recovery(output, asset, digests) == fixture["after_exit"]

    with asset.open("ab") as regenerated:
        regenerated.write(b"new archive build")
    digests[sbom.digest(asset)] = "retry"
    assert sbom.finalize(root, raw, asset, PLATFORM, KIND, VERSION, COMMIT) == output
    manifest = release.checksums(directory, VERSION, COMMIT)

    assert observe_recovery(output, asset, digests) == fixture["after_retry"]
    assert (directory / "SHA256SUMS").read_bytes() == manifest
    assert set(directory.iterdir()) == {*files, directory / "SHA256SUMS"}
