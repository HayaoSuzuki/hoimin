from __future__ import annotations

import json
from collections.abc import Generator
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
from contextvars import ContextVar
from dataclasses import dataclass, field
from pathlib import Path
from threading import Condition
from typing import Literal, TypedDict
from unittest.mock import patch

import pytest
from sbom_fixtures import COMMIT, capture_file, source_tree

from tools import sbom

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


class FinalizeIOError(OSError):
    """A scripted file-operation failure."""


def cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/sbom-finalize.jsonl"
    rows = [
        json.loads(line) for line in corpus.read_text(encoding="utf-8").splitlines()
    ]
    return [pytest.param(row, id=f"{row['layout']}-{row['id']}") for row in rows]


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
    layout: Literal["shared", "private"]
    caller: ContextVar[str] = field(default_factory=lambda: ContextVar("sbom-caller"))
    changed: Condition = field(default_factory=Condition)
    cursor: int = 0
    checked: dict[str, str] = field(default_factory=dict)
    moved: dict[str, str] = field(default_factory=dict)

    def candidate_for(self, who: str) -> Path:
        if self.layout == "private":
            return self.output.with_name(f".{self.output.name}.{who}.tmp")
        return self.output.with_name(self.output.stem + ".tmp")

    def use_private_candidate_paths(self, mocks: ExitStack) -> None:
        with_suffix = Path.with_suffix

        def choose_path(path: Path, suffix: str) -> Path:
            if path == self.output and suffix == ".tmp":
                return self.candidate_for(self.caller.get())
            return with_suffix(path, suffix)

        mocks.enter_context(
            patch.object(Path, "with_suffix", autospec=True, side_effect=choose_path)
        )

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
        unlink = Path.unlink

        def write_candidate(path: Path, data: str, *, encoding: str) -> int:
            assert path == self.candidate_for(self.caller.get())
            with self.operation("write") as action:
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
            assert path == self.candidate_for(self.caller.get())
            with self.operation("validate"):
                validate(path, asset, *identity)
                self.checked[self.caller.get()] = document_at(path)

        def replace_candidate(path: Path, target: Path) -> Path:
            assert path == self.candidate_for(self.caller.get())
            assert target == self.output
            with self.operation("replace") as action:
                if action == "replace_refused":
                    msg = "rename_failed"
                    raise FinalizeIOError(msg)
                published = replace(path, target)
                self.moved[self.caller.get()] = document_at(published)
                return published

        def unlink_candidate(path: Path, *, missing_ok: bool = False) -> None:
            assert path == self.candidate_for(self.caller.get())
            with self.operation("unlink") as action:
                if action == "unlink_refused":
                    msg = "cleanup_failed"
                    raise FinalizeIOError(msg)
                unlink(path, missing_ok=missing_ok)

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
            patch.object(Path, "unlink", autospec=True, side_effect=unlink_candidate)
        )

    def classify(self, error: OSError | ValueError) -> str:
        candidate = self.candidate_for(self.caller.get())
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
    root = tmp_path.resolve()
    source_tree(root)
    raw = capture_file(root, TARGET)
    output = root / sbom.filename(VERSION, PLATFORM, KIND)
    output.write_bytes(ORIGINAL)
    assets = {caller: root / f"artifact-{caller}.tar.gz" for caller in ("a", "b")}
    for caller, asset in assets.items():
        asset.write_bytes(f"artifact {caller}".encode())

    replay = Replay(fixture["events"], output, fixture["layout"])
    with ExitStack() as mocks, ThreadPoolExecutor(max_workers=2) as pool:
        if replay.layout == "private":
            replay.use_private_candidate_paths(mocks)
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
        "candidate_a": document_at(replay.candidate_for("a")),
        "candidate_b": document_at(replay.candidate_for("b"))
        if replay.layout == "private"
        else "absent",
        "published": document_at(output),
    }
    assert results == fixture["expected"]
