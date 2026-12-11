from __future__ import annotations

import hashlib
import json
import shutil
import sys
from contextlib import ExitStack
from dataclasses import dataclass, field
from pathlib import Path
from typing import TypedDict
from unittest.mock import patch

import pytest
from test_release import command

from tools import capture_sbom
from tools.release_version import VERSION_FILES

ROOT = Path(__file__).resolve().parents[1]
MEMBERS = ("hoimin-cli", "hoimin-core", "hoimin-python", "hoimin-budget-math")
ORIGINAL = b"original Cargo.lock\n"
CHANGED = b"updated Cargo.lock\n"
PREFIX_LENGTH = 6
PREVIOUS_OUTPUT = b"previous capture"
BOM = {"bomFormat": "CycloneDX"}
WRITE_FAILED = "writeFailed"

CONTENDER = """\
import json
import sys
from pathlib import Path

from tools import capture_sbom
from tools.directory_lock import directory_lock
from tools.release_version import update_version_files

checkout = Path(sys.argv[1])

def generate(project, *args):
    if args == ("cargo", "cyclonedx", "--version"):
        return f"cargo-cyclonedx-cyclonedx {capture_sbom.GENERATOR_VERSION}"
    if args[:2] == ("cargo", "cyclonedx"):
        sidecar = project / "crates/hoimin-cli/hoimin-release-sbom.json"
        sidecar.write_text(json.dumps({"bomFormat": "CycloneDX"}), encoding="utf-8")
    return "rustc contender"

try:
    if sys.argv[2] == "version":
        update_version_files(checkout, "1.2.3")
    else:
        with directory_lock(checkout, blocking=False):
            pass
        capture_sbom.run = generate
        output = checkout / "target/sbom/contender.json"
        capture_sbom.capture(checkout, "second-target", output)
except BlockingIOError:
    sys.exit(17)
"""


class CheckoutLeaseFixture(TypedDict):
    schema: int
    contender: str
    blocked: bool
    cleaned: bool
    retry_allowed: bool
    version_changed: bool


def corpus_cases(mode: str, id_key: str) -> list[object]:
    path = ROOT / "formal/HoiminOracle/corpus/sbom-capture.jsonl"
    cases = (json.loads(line) for line in path.read_text(encoding="utf-8").splitlines())
    return [
        pytest.param(case, id=case[id_key]) for case in cases if case["mode"] == mode
    ]


@pytest.mark.parametrize("fixture", corpus_cases("checkout-lease", "contender"))
def test_capture_holds_checkout_until_sidecar_cleanup(
    tmp_path: Path, fixture: CheckoutLeaseFixture, monkeypatch: pytest.MonkeyPatch
) -> None:
    assert fixture["schema"] == 1
    contender = fixture["contender"]
    checkout = tmp_path.resolve()
    for name in VERSION_FILES:
        shutil.copyfile(ROOT / name, checkout / name)
    lock = checkout / "Cargo.lock"
    before = lock.read_bytes()
    sidecar = checkout / "crates/hoimin-cli/hoimin-release-sbom.json"
    sidecar.parent.mkdir(parents=True)

    def generate(_checkout: Path, *args: str) -> str:
        if args == ("cargo", "cyclonedx", "--version"):
            return f"cargo-cyclonedx-cyclonedx {capture_sbom.GENERATOR_VERSION}"
        if args[:2] == ("cargo", "cyclonedx"):
            sidecar.write_text(json.dumps(BOM), encoding="utf-8")
            busy = command(
                sys.executable, "-c", CONTENDER, str(checkout), contender, cwd=ROOT
            )
            assert busy.returncode == (17 if fixture["blocked"] else 0), busy.stderr
            assert sidecar.read_bytes() == json.dumps(BOM).encode()
            assert lock.read_bytes() == before
        return "rustc fixture"

    monkeypatch.setattr(capture_sbom, "run", generate)
    output = checkout / "target/sbom/capture.json"
    capture_sbom.capture(checkout, "x86_64-unknown-linux-gnu", output)

    assert (
        json.loads(output.read_bytes())["lock_sha256"]
        == hashlib.sha256(before).hexdigest()
    )
    assert (not sidecar.exists()) == fixture["cleaned"]
    retried = command(
        sys.executable, "-c", CONTENDER, str(checkout), contender, cwd=ROOT
    )
    assert retried.returncode == (0 if fixture["retry_allowed"] else 17), retried.stderr
    assert (lock.read_bytes() != before) == fixture["version_changed"]
    if contender == "capture":
        peer = json.loads((output.parent / "contender.json").read_bytes())
        assert peer["lock_sha256"] == hashlib.sha256(before).hexdigest()
        assert peer["rustc"] == "rustc contender"
        assert not sidecar.exists()


class Attempt(TypedDict):
    stale: list[str]
    body: str
    lock: str
    generated: list[str]
    inspect_ok: bool
    restore_failed_with: str | None
    destination: str
    write: str


class Observation(TypedDict):
    result: str
    lock: str
    sidecars: list[str]
    output: str


class Fixture(TypedDict):
    schema: int
    mode: str
    id: str
    attempt: Attempt
    hardlinked: bool
    expected: Observation


class CaptureError(OSError):
    """Injected tool or file error with a stable observation label."""


def place_sidecars(paths: list[Path], layout: list[str]) -> None:
    for path, entry in zip(paths, layout, strict=True):
        if entry == "blocked":
            path.mkdir()
        elif entry == "file":
            path.write_bytes(json.dumps(BOM).encode())
        else:
            assert entry == "missing"


def read_sidecar(path: Path) -> str:
    if path.is_dir():
        return "blocked"
    if not path.exists():
        return "missing"
    return "file" if json.loads(path.read_bytes()) == BOM else "capture"


def classify_value_error(error: ValueError) -> str:
    if isinstance(error, json.JSONDecodeError):
        return "bodyFailed:badBom"
    if str(error).startswith("unexpected SBOM generator:"):
        return "bodyFailed:wrongVersion"
    if str(error).startswith("SBOM generation changed Cargo.lock;"):
        return "changedLock"
    raise error


@dataclass
class CaptureFixture:
    root: Path
    attempt: Attempt
    hardlinked: bool
    lock: Path = field(init=False)
    paths: list[Path] = field(init=False)
    output: Path = field(init=False)
    calls: list[tuple[str, ...]] = field(default_factory=list)
    output_write: str = "previous"

    def __post_init__(self) -> None:
        self.lock = self.root / "Cargo.lock"
        self.lock.write_bytes(ORIGINAL)
        self.paths = [
            self.root / "crates" / member / "hoimin-release-sbom.json"
            for member in MEMBERS
        ]
        for path in self.paths:
            path.parent.mkdir(parents=True)
        place_sidecars(self.paths, self.attempt["stale"])
        self.output = {
            "separate": self.root / "output" / "capture.json",
            "lock": self.lock,
            "cliSidecar": self.paths[0],
        }[self.attempt["destination"]]
        if self.hardlinked:
            assert self.output == self.lock
            self.output = self.root / "linked-output.json"
            self.output.hardlink_to(self.lock)
        if self.attempt["destination"] == "separate":
            if self.attempt["write"] == "mkdirFailed":
                self.output.parent.write_bytes(b"parent is a file")
            else:
                self.output.parent.mkdir()
                self.output.write_bytes(PREVIOUS_OUTPUT)

    def run(self, project: Path, *args: str) -> str:
        assert project == self.root
        self.calls.append(args)
        body = self.attempt["body"]
        if args == ("cargo", "cyclonedx", "--version"):
            assert all(not path.exists() for path in self.paths)
            if body == "wrongVersion":
                return "unexpected generator"
            return "cargo-cyclonedx-cyclonedx 0.5.7"
        if args[:2] == ("cargo", "metadata"):
            return "metadata fixture"
        if args[:2] == ("cargo", "cyclonedx"):
            self.generate()
            return "generator fixture"
        assert args == ("rustc", "-vV")
        if body == "rustcFailure":
            msg = "bodyFailed:rustcFailure"
            raise CaptureError(msg)
        return "rustc fixture"

    def generate(self) -> None:
        place_sidecars(self.paths, self.attempt["generated"])
        if self.attempt["lock"] == "changed":
            # Tool side effects precede the restoration write.
            with self.lock.open("wb") as lock:
                lock.write(CHANGED)
        elif self.attempt["lock"] == "missing":
            self.lock.unlink()
        if self.attempt["body"] == "badBom":
            self.paths[0].write_bytes(b"{")
        if self.attempt["body"] == "cargoFailure":
            msg = "bodyFailed:cargoFailure"
            raise CaptureError(msg)

    def classify_error(self, error: OSError | ValueError) -> str:
        if isinstance(error, CaptureError):
            return str(error)
        if (
            isinstance(error, (IsADirectoryError, PermissionError))
            and self.paths[1].is_dir()
        ):
            return "cleanupFailed" if self.calls else "precleanFailed"
        if isinstance(error, FileNotFoundError) and error.filename == str(
            self.paths[0]
        ):
            return "bodyFailed:missingBom"
        if isinstance(error, FileExistsError) and error.filename == str(
            self.output.parent
        ):
            return "mkdirFailed"
        if isinstance(error, ValueError):
            return classify_value_error(error)
        raise error

    def execute(self) -> str:
        read_bytes = Path.read_bytes
        write_bytes = Path.write_bytes
        write_text = Path.write_text

        def inspect(path: Path) -> bytes:
            if path == self.lock and self.calls and not self.attempt["inspect_ok"]:
                msg = "inspectFailed"
                raise CaptureError(msg)
            return read_bytes(path)

        def restore(path: Path, data: bytes) -> int:
            if path == self.lock and self.attempt["restore_failed_with"] is not None:
                assert data == ORIGINAL
                assert self.attempt["restore_failed_with"] == "prefix"
                write_bytes(path, data[:PREFIX_LENGTH])
                msg = "restoreFailed"
                raise CaptureError(msg)
            return write_bytes(path, data)

        def write_capture(path: Path, data: str, *, encoding: str) -> int:
            assert path == self.output
            write = self.attempt["write"]
            if write == "failed":
                raise CaptureError(WRITE_FAILED)
            if write in {"prefixWritten", "truncated"}:
                length = PREFIX_LENGTH if write == "prefixWritten" else 0
                write_bytes(path, data.encode(encoding)[:length])
                self.output_write = "prefix"
                raise CaptureError(WRITE_FAILED)
            length = write_text(path, data, encoding=encoding)
            self.output_write = "capture"
            if write == "writtenWithoutSuccess":
                raise CaptureError(WRITE_FAILED)
            return length

        with ExitStack() as mocks:
            mocks.enter_context(
                patch.object(capture_sbom, "run", autospec=True, side_effect=self.run)
            )
            mocks.enter_context(
                patch.object(Path, "read_bytes", autospec=True, side_effect=inspect)
            )
            mocks.enter_context(
                patch.object(Path, "write_bytes", autospec=True, side_effect=restore)
            )
            mocks.enter_context(
                patch.object(
                    Path, "write_text", autospec=True, side_effect=write_capture
                )
            )
            try:
                capture_sbom.capture(self.root, "x86_64-unknown-linux-gnu", self.output)
            except (OSError, ValueError) as error:
                return self.classify_error(error)
        return "success"


@pytest.mark.parametrize("fixture", corpus_cases("internal-fixture", "id"))
def test_capture_matches_lean(tmp_path: Path, fixture: Fixture) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    attempt = CaptureFixture(
        tmp_path.resolve(), fixture["attempt"], fixture["hardlinked"]
    )
    result = attempt.execute()

    bytes_to_lock = {
        ORIGINAL: "original",
        CHANGED: "changed",
        ORIGINAL[:PREFIX_LENGTH]: "prefix",
    }
    lock_state = (
        bytes_to_lock.get(attempt.lock.read_bytes(), "capture")
        if attempt.lock.exists()
        else "missing"
    )
    assert (
        Observation(
            result=result,
            lock=lock_state,
            sidecars=[read_sidecar(path) for path in attempt.paths],
            output=attempt.output_write,
        )
        == fixture["expected"]
    )
    captured = {
        "bom": BOM,
        "lock_sha256": hashlib.sha256(ORIGINAL).hexdigest(),
        "rustc": "rustc fixture",
    }
    if attempt.output_write == "capture":
        assert json.loads(attempt.output.read_bytes()) == captured
    elif attempt.output_write == "prefix":
        length = PREFIX_LENGTH if attempt.attempt["write"] == "prefixWritten" else 0
        assert attempt.output.read_bytes() == json.dumps(captured).encode()[:length]
    elif (
        attempt.attempt["destination"] == "separate" and attempt.output.parent.is_dir()
    ):
        assert attempt.output.read_bytes() == PREVIOUS_OUTPUT
