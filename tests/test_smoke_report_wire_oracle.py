from __future__ import annotations

import json
import subprocess
import sys
from compression import zstd
from pathlib import Path
from typing import NotRequired, TypedDict

import pytest
import wheel_smoke

ROOT = Path(__file__).resolve().parents[1]


class Fixture(TypedDict):
    schema: int
    mode: str
    stdout: str
    report: str
    encoding: str
    exit_failure: str | None
    duplicate_checked_field: NotRequired[bool]
    invalid_variant: NotRequired[bool]
    invalid_evidence: NotRequired[bool]
    invalid_status: NotRequired[bool]
    invalid_summary: NotRequired[bool]
    invalid_lifecycle: NotRequired[bool]
    invalid_process_evidence: NotRequired[bool]
    jsonl_valid: bool
    expected: bool


def cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/smoke-report-wire.jsonl"
    with corpus.open(encoding="utf-8") as lines:
        rows = map(json.loads, lines)
        return [pytest.param(row, id=row["id"]) for row in rows]


def exercise_with_report(
    directory: Path,
    monkeypatch: pytest.MonkeyPatch,
    stdout: bytes,
    report: bytes,
) -> None:
    executable = directory / "hoimin.py"
    executable.write_text(
        """\
import sys
from pathlib import Path

if sys.argv[1] == "--version":
    print("hoimin 1.2.3")
elif sys.argv[1] == "--help":
    print("Usage: hoimin")
else:
    source = Path(__file__).parent
    path = Path(sys.argv[sys.argv.index("--report-out") + 1])
    path.write_bytes((source / "saved.zst").read_bytes())
    sys.stdout.buffer.write((source / "stdout").read_bytes())
""",
        encoding="utf-8",
    )
    (directory / "stdout").write_bytes(stdout)
    (directory / "saved.zst").write_bytes(report)
    run = wheel_smoke.run

    def run_python(
        argv: list[str], *, cwd: Path, env: dict[str, str], text: bool = True
    ) -> subprocess.CompletedProcess[str] | subprocess.CompletedProcess[bytes]:
        # Use the real pipe settings while launching the fixture with Python.
        command = [sys.executable, *argv]
        if text:
            return run(command, cwd=cwd, env=env)
        return run(command, cwd=cwd, env=env, text=False)

    monkeypatch.setattr(wheel_smoke, "run", run_python)
    wheel_smoke.exercise_cli(
        executable, Path(sys.executable), directory / "project", "1.2.3"
    )


@pytest.mark.parametrize("fixture", cases())
def test_smoke_checks_the_exact_subprocess_report(
    fixture: Fixture, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    stdout = fixture["stdout"].encode("utf-8")
    payload = fixture["report"].encode("utf-8")
    frame = zstd.compress(payload)
    report = {
        "complete": frame,
        "truncated": frame[:-1],
        "trailing": frame + zstd.compress(b""),
        "plain": payload,
    }[fixture["encoding"]]
    if fixture["expected"]:
        exercise_with_report(tmp_path, monkeypatch, stdout, report)
    elif not fixture["jsonl_valid"]:
        with pytest.raises(json.JSONDecodeError):
            exercise_with_report(tmp_path, monkeypatch, stdout, report)
    elif fixture.get("duplicate_checked_field") is True:
        with pytest.raises(AssertionError, match="duplicate field in smoke report"):
            exercise_with_report(tmp_path, monkeypatch, stdout, report)
    elif fixture.get("invalid_variant") is True:
        with pytest.raises(
            AssertionError, match=r"smoke report (outcome|termination) requires"
        ):
            exercise_with_report(tmp_path, monkeypatch, stdout, report)
    elif fixture.get("invalid_evidence") is True:
        with pytest.raises(
            AssertionError,
            match=(
                r"smoke report (execution|output reference|elapsed time|reused outcome)"
                r" requires|duplicate field in smoke report"
            ),
        ):
            exercise_with_report(tmp_path, monkeypatch, stdout, report)
    elif fixture.get("invalid_status") is True:
        with pytest.raises(
            AssertionError, match="mutant status does not match its outcome"
        ):
            exercise_with_report(tmp_path, monkeypatch, stdout, report)
    elif fixture.get("invalid_summary") is True:
        with pytest.raises(
            AssertionError,
            match=(
                r"smoke report (summary (counts|score)|completed run)"
                r"|duplicate field in smoke report"
            ),
        ):
            exercise_with_report(tmp_path, monkeypatch, stdout, report)
    elif fixture.get("invalid_lifecycle") is True:
        with pytest.raises(AssertionError, match="smoke report lifecycle"):
            exercise_with_report(tmp_path, monkeypatch, stdout, report)
    elif fixture.get("invalid_process_evidence") is True:
        with pytest.raises(
            AssertionError,
            match=(
                r"smoke report (baseline|termination|output reference|resource control"
                r"|requires a valid resource mode)|duplicate field in smoke report"
            ),
        ):
            exercise_with_report(tmp_path, monkeypatch, stdout, report)
    else:
        error = {
            "summary": r"unsuccessful summary|exit_code must be an integer",
            "mutant": "smoke report termination requires a signed 32-bit Exit code",
            None: r"saved report|mutation run did not complete",
        }[fixture["exit_failure"]]
        with pytest.raises(AssertionError, match=error):
            exercise_with_report(tmp_path, monkeypatch, stdout, report)
