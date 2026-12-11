from __future__ import annotations

import io
import json
from collections.abc import Generator
from contextlib import contextmanager
from email.message import Message
from pathlib import Path
from types import SimpleNamespace
from typing import Literal, NoReturn, NotRequired, TypedDict, override
from unittest.mock import patch
from urllib.error import HTTPError

import pytest
from test_pypi_index_verification_oracle import (
    COMMIT,
    NAMES,
    TAG,
    IndexName,
    IndexReplay,
    Wheel,
    record,
)

from tools import pypi_provenance

ROOT = Path(__file__).resolve().parents[1]
NORMAL: Wheel = {
    "reported": "original",
    "at_inventory": "original",
    "downloaded": "original",
    "at_download_check": "original",
    "statement": "original",
    "at_statement_check": "original",
}


class Attempt(TypedDict):
    response: str
    duration: int
    oversleep: int
    start_lag: int
    replace_at_metadata: NotRequired[bool]
    replace_during_sleep: NotRequired[bool]


class Fixture(TypedDict):
    schema: int
    mode: str
    id: str
    purpose: Literal["inspect", "verify"]
    attempts: list[Attempt]
    expected: dict[str, object]


def cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/pypi-propagation.jsonl"
    rows = map(json.loads, corpus.read_text(encoding="utf-8").splitlines())
    return [pytest.param(row, id=row["id"]) for row in rows]


class PropagationReplay(IndexReplay):
    def __init__(
        self, directory: Path, attempts: list[Attempt], index: IndexName = "testpypi"
    ) -> None:
        super().__init__(directory, [NORMAL] * len(NAMES), index)
        self.attempts = attempts
        self.now = 0.0
        self.starts: list[float] = []
        self.sleeps: list[float] = []
        self.errors: dict[HTTPError, tuple[str, int]] = {}
        self.download_roots: set[Path] = set()

    @property
    def current_attempt(self) -> Attempt:
        return self.attempts[len(self.starts) - 1]

    def monotonic(self) -> float:
        return self.now

    def sleep(self, seconds: float) -> None:
        self.sleeps.append(seconds)
        self.now += seconds + self.current_attempt["oversleep"]
        if self.current_attempt.get("replace_during_sleep") is True:
            self.replace_staged_wheel()

    def replace_staged_wheel(self) -> None:
        name = NAMES[0]
        (self.directory / name).write_bytes(self.contents[name]["updated"])

    def fail(self, url: str, status: int) -> NoReturn:
        self.now += self.current_attempt["duration"]
        error = HTTPError(url, status, "scripted index response", Message(), None)
        self.errors[error] = (self.current_attempt["response"], len(self.starts) - 1)
        raise error

    @override
    def fetch_json(self, url: str) -> dict[str, object]:
        if url == f"{self.base}/pypi/hoimin/{TAG[1:]}/json":
            assert all(not root.exists() for root in self.download_roots)
            self.now += self.attempts[len(self.starts)]["start_lag"]
            self.starts.append(self.now)
            response = self.current_attempt["response"]
            if self.current_attempt.get("replace_at_metadata") is True:
                self.replace_staged_wheel()
            if response == "replacement_inventory":
                name = NAMES[0]
                self.wheels[name] = {
                    "reported": "updated",
                    "at_inventory": "updated",
                    "downloaded": "updated",
                    "at_download_check": "updated",
                    "statement": "updated",
                    "at_statement_check": "updated",
                }
                self.records[-1] = record(
                    name, self.digest(name, "updated"), self.packages
                )
            if response in {"metadata_404", "http_503"}:
                self.events.append(["release_metadata", 0])
                self.fail(url, 404 if response == "metadata_404" else 503)
            if response == "incomplete_inventory":
                self.events.append(["release_metadata", 0])
                return {"urls": self.records[:-1]}
        elif (
            url == f"{self.base}/integrity/hoimin/{TAG[1:]}/{NAMES[1]}/provenance"
            and self.current_attempt["response"] == "provenance_404"
        ):
            self.emit("provenance", NAMES[1])
            self.fail(url, 404)
        return super().fetch_json(url)

    @override
    def urlopen(self, url: str, *, timeout: int) -> io.BytesIO:
        if (
            url == self.packages + NAMES[1]
            and self.current_attempt["response"] == "download_404"
        ):
            self.emit("download", NAMES[1])
            self.fail(url, 404)
        return super().urlopen(url, timeout=timeout)

    @override
    def verify_build(self, wheel: Path, bundle: Path, commit: str) -> None:
        if wheel.parent != self.directory:
            self.download_roots.add(wheel.parent)
        super().verify_build(wheel, bundle, commit)

    @contextmanager
    def instrument_propagation(self) -> Generator[None]:
        clock = SimpleNamespace(monotonic=self.monotonic, sleep=self.sleep)
        with self.instrument(), patch.object(pypi_provenance, "time", clock):
            yield


@pytest.mark.parametrize("fixture", cases())
def test_full_pypi_propagation_matches_lean(fixture: Fixture, tmp_path: Path) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    replay = PropagationReplay(tmp_path, fixture["attempts"])
    error_from = None
    try:
        with replay.instrument_propagation():
            visible = pypi_provenance.verify_with_propagation(
                "testpypi",
                TAG,
                COMMIT,
                tmp_path,
                allow_missing=fixture["purpose"] == "inspect",
            )
        result = "verified" if visible else "absent"
    except HTTPError as error:
        result, error_from = replay.errors[error]
    except ValueError as error:
        if (
            str(error)
            != "Partial or mismatching index publication; refusing automatic repair"
        ):
            raise
        result = "incomplete_inventory"
        error_from = len(replay.starts) - 1
    assert all(not root.exists() for root in replay.download_roots)
    assert {
        "result": result,
        "error_from": error_from,
        "starts": replay.starts,
        "sleeps": replay.sleeps,
        "events": replay.events,
    } == fixture["expected"]
