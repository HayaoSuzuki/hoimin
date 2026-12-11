from __future__ import annotations

import json
import os
import subprocess
import sys
from compression import zstd
from pathlib import Path
from typing import Literal, NotRequired, TypedDict, cast

import pytest
import wheel_smoke

ROOT = Path(__file__).resolve().parents[1]


class NativeReadback(TypedDict):
    outcome: str
    rows: NotRequired[list[str]]


class ReadbackPlan(TypedDict):
    captured: NativeReadback
    replacement: NotRequired[NativeReadback]


class FileAdmissionPlan(TypedDict):
    opened: str
    outcome: str
    replacement: NotRequired[str]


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
    native_readback: NotRequired[ReadbackPlan]
    file_admission: NotRequired[FileAdmissionPlan]
    jsonl_valid: bool
    expected: bool


def cases(section: str = "wire") -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/smoke-report-wire.jsonl"
    with corpus.open(encoding="utf-8") as lines:
        rows = map(json.loads, lines)
        return [
            pytest.param(row, id=row["id"])
            for row in rows
            if next(
                (
                    key
                    for key in (
                        "native_readback",
                        "file_admission",
                        "capture_budget",
                        "diagnostic_preview",
                    )
                    if key in row
                ),
                "wire",
            )
            == section
        ]


class CaptureChunk(TypedDict):
    channel: Literal["stdout", "stderr"]
    bytes: int


class CaptureBudget(TypedDict):
    limit: int
    chunks: list[CaptureChunk]
    overflow: str | None
    stdout_bytes: int
    stderr_bytes: int


class CaptureFixture(TypedDict):
    capture_budget: CaptureBudget


class DiagnosticPreview(TypedDict):
    format: Literal["text", "quoted", "bytes"]
    limit: int
    source: str
    head: str | list[int]
    tail: str | list[int]
    omitted: int


class DiagnosticFixture(TypedDict):
    diagnostic_preview: DiagnosticPreview


@pytest.mark.parametrize("fixture", cases("diagnostic_preview"))
def test_smoke_diagnostic_preview_matches_lean(
    fixture: DiagnosticFixture, monkeypatch: pytest.MonkeyPatch
) -> None:
    plan = fixture["diagnostic_preview"]
    monkeypatch.setattr(wheel_smoke, "DIAGNOSTIC_PREVIEW_LIMIT", plan["limit"])
    source: str | bytes = plan["source"]
    head: str | bytes
    tail: str | bytes
    if plan["format"] == "bytes":
        source = source.encode()
        assert isinstance(plan["head"], list)
        assert isinstance(plan["tail"], list)
        head = bytes(plan["head"])
        tail = bytes(plan["tail"])
    else:
        assert isinstance(plan["head"], str)
        assert isinstance(plan["tail"], str)
        head = plan["head"]
        tail = plan["tail"]

    quoted = plan["format"] == "quoted"
    render = repr if quoted else str
    expected = render(head)
    omitted = plan["omitted"]
    if omitted:
        unit = "bytes" if isinstance(source, bytes) else "characters"
        expected += (
            f"\n... {omitted} {unit} omitted ({len(source)} total) ...\n{render(tail)}"
        )
    assert wheel_smoke.format_diagnostic_preview(source, quote_text=quoted) == expected


@pytest.mark.parametrize("fixture", cases("capture_budget"))
def test_smoke_subprocess_capture_budget(
    fixture: CaptureFixture, tmp_path: Path
) -> None:
    budget = fixture["capture_budget"]
    writes = []
    for chunk in budget["chunks"]:
        channel = chunk["channel"]
        payload = channel[-1].encode()
        writes.append(
            f"sys.{channel}.buffer.write({payload!r} * {chunk['bytes']}); "
            f"sys.{channel}.buffer.flush()"
        )
    command = [sys.executable, "-c", "; ".join(["import sys", *writes])]
    environment = wheel_smoke.isolated_environment(os.environ)
    if (overflow := budget["overflow"]) is not None:
        with pytest.raises(AssertionError, match=rf"{overflow} exceeds .*output limit"):
            wheel_smoke.run(
                command,
                cwd=tmp_path,
                env=environment,
                text=False,
                output_limit=budget["limit"],
            )
        return
    result = wheel_smoke.run(
        command, cwd=tmp_path, env=environment, text=False, output_limit=budget["limit"]
    )
    assert result.stdout == b"t" * budget["stdout_bytes"]
    assert result.stderr == b"r" * budget["stderr_bytes"]


def exercise_with_report(
    directory: Path,
    monkeypatch: pytest.MonkeyPatch,
    stdout: bytes,
    report: bytes,
    readback: ReadbackPlan | None = None,
) -> None:
    executable = directory / "hoimin.py"
    executable.write_text(
        """\
import json
import sys
from pathlib import Path

source = Path(__file__).parent
if sys.argv[1] == "--version":
    print("hoimin 1.2.3")
elif sys.argv[1] == "--help":
    print("Usage: hoimin")
elif sys.argv[1] == "progress":
    plan = json.loads((source / "readback.json").read_text(encoding="utf-8"))
    archive = (source / "saved.zst").read_bytes()
    first, second = map(Path, sys.argv[2:])
    assert first == second
    observed = plan["captured"]
    if "replacement" in plan:
        replacement = (source / "replacement.zst").read_bytes()
        Path("run.jsonl.zst").write_bytes(replacement)
        if first.read_bytes() == replacement:
            observed = plan["replacement"]
        else:
            assert first.read_bytes() == archive
    else:
        assert first.read_bytes() == archive

    if observed["outcome"] == "command_failed":
        print("fixture native reader rejected the report", file=sys.stderr)
        sys.exit(2)
    if observed["outcome"] == "invalid_json":
        print("not JSON")
    elif observed["outcome"] == "invalid_inputs":
        print('{"inputs":{}}')
    else:
        entries = []
        for kind in observed["rows"]:
            row = {"source": str(first), "usable": True, "reason": None}
            if kind == "unusable":
                row.update(usable=False, reason="baseline_failed")
            elif kind == "wrong_source":
                row.update(source="unrelated")
            elif kind == "contradictory":
                row.update(reason="baseline_failed")
            elif kind == "truthy":
                row.update(usable=1)
            elif kind == "missing_reason":
                del row["reason"]
            encoded = json.dumps(row)
            if kind == "repeated_source":
                encoded = '{"source":"unrelated",' + encoded[1:]
            entries.append(encoded)
        print('{"inputs":[' + ",".join(entries) + "]}")
else:
    assert sys.argv[1] == "run"
    path = Path(sys.argv[sys.argv.index("--report-out") + 1])
    if (source / "file-admission").exists():
        prepared = source / "prepared-report"
        if prepared.exists():
            prepared.replace(path)
    else:
        path.write_bytes((source / "saved.zst").read_bytes())
    sys.stdout.buffer.write((source / "stdout").read_bytes())
""",
        encoding="utf-8",
    )
    (directory / "stdout").write_bytes(stdout)
    (directory / "saved.zst").write_bytes(report)
    if readback is None:
        readback = {"captured": {"outcome": "inputs", "rows": ["snapshot", "snapshot"]}}
    (directory / "readback.json").write_text(json.dumps(readback), encoding="utf-8")
    if "replacement" in readback:
        (directory / "replacement.zst").write_bytes(zstd.compress(b"replaced"))
    run = wheel_smoke.run

    def run_python(
        argv: list[str],
        *,
        cwd: Path,
        env: dict[str, str],
        text: bool = True,
        output_limit: int | None = None,
    ) -> subprocess.CompletedProcess[str] | subprocess.CompletedProcess[bytes]:
        # Use the real pipe settings while launching the fixture with Python.
        command = [sys.executable, *argv]
        if text:
            return run(command, cwd=cwd, env=env)
        return run(command, cwd=cwd, env=env, text=False, output_limit=output_limit)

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


@pytest.mark.parametrize("fixture", cases("native_readback"))
def test_smoke_requires_native_readback(
    fixture: Fixture, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    assert fixture["encoding"] == "complete"
    stdout = fixture["stdout"].encode("utf-8")
    report = zstd.compress(fixture["report"].encode("utf-8"))
    readback = fixture["native_readback"]
    if fixture["expected"]:
        exercise_with_report(tmp_path, monkeypatch, stdout, report, readback)
    elif readback["captured"]["outcome"] == "invalid_json":
        with pytest.raises(json.JSONDecodeError):
            exercise_with_report(tmp_path, monkeypatch, stdout, report, readback)
    else:
        error = r"smoke report readback|command failed \(2\)|duplicate field"
        with pytest.raises(AssertionError, match=error):
            exercise_with_report(tmp_path, monkeypatch, stdout, report, readback)


def prepare_report_entry(path: Path, entry: str, report: bytes) -> None:
    if entry.startswith("symlink_to_"):
        target = path.with_name(f"{path.name}-target")
        prepare_report_entry(target, entry.removeprefix("symlink_to_"), report)
        path.symlink_to(target)
    elif entry == "fifo":
        assert hasattr(os, "mkfifo")
        os.mkfifo(path)
    elif entry == "directory":
        path.mkdir()
    elif entry == "different_bytes":
        path.write_bytes(zstd.compress(b"different report"))
    elif entry == "regular":
        path.write_bytes(report)
    else:
        assert entry == "missing"


def exercise_file_admission(directory: Path) -> None:
    fixture = cast("Fixture", json.loads((directory / "case.json").read_bytes()))
    report = zstd.compress(fixture["report"].encode("utf-8"))
    plan = fixture["file_admission"]
    (directory / "file-admission").touch()
    prepare_report_entry(directory / "prepared-report", plan["opened"], report)
    replacement = directory / "replacement-report"
    with pytest.MonkeyPatch.context() as patch:
        if "replacement" in plan:
            prepare_report_entry(replacement, plan["replacement"], report)
            producer = directory / "project" / "run.jsonl.zst"
            open_fd = os.open

            def substitute_after_open(
                path: str | bytes | os.PathLike[str] | os.PathLike[bytes],
                flags: int,
                mode: int = 0o777,
                *,
                dir_fd: int | None = None,
            ) -> int:
                fd = open_fd(path, flags, mode, dir_fd=dir_fd)
                if os.fspath(path) == str(producer):
                    try:
                        replacement.replace(producer)
                    except BaseException:
                        os.close(fd)
                        raise
                return fd

            patch.setattr(os, "open", substitute_after_open)
        try:
            exercise_with_report(
                directory, patch, fixture["stdout"].encode("utf-8"), report
            )
        finally:
            assert not replacement.exists(), (
                "fixture did not replace the opened report path"
            )


@pytest.mark.parametrize("fixture", cases("file_admission"))
def test_smoke_checks_the_opened_report_file(fixture: Fixture, tmp_path: Path) -> None:
    plan = fixture["file_admission"]
    entries = (plan["opened"], plan.get("replacement", ""))
    if any("fifo" in entry for entry in entries) and not hasattr(os, "mkfifo"):
        pytest.skip("FIFO fixtures require mkfifo")
    if os.name == "nt" and (
        "replacement" in plan or plan["opened"].startswith("symlink_to_")
    ):
        pytest.skip("this fixture uses POSIX link or rename behavior")

    (tmp_path / "case.json").write_text(json.dumps(fixture), encoding="utf-8")
    program = (
        "import sys; from pathlib import Path; sys.path.insert(0, sys.argv[1]); "
        "from test_smoke_report_wire_oracle import exercise_file_admission; "
        "exercise_file_admission(Path(sys.argv[2]))"
    )
    # A disposable test process bounds a blocking regression at the OS open.
    observed = subprocess.run(  # noqa: S603
        [sys.executable, "-c", program, str(ROOT / "tests"), str(tmp_path)],
        capture_output=True,
        text=True,
        check=False,
        timeout=8,
    )
    if fixture["expected"]:
        assert observed.returncode == 0, observed.stderr
        return
    assert observed.returncode == 1, observed.stderr
    expected_error = {
        "non_regular": "smoke input must be a regular file",
        "different_bytes": "saved report differs from stdout",
        "missing": "FileNotFoundError",
    }[plan["outcome"]]
    if os.name == "nt" and plan["opened"] == "directory":
        assert "PermissionError" in observed.stderr or expected_error in observed.stderr
    else:
        assert expected_error in observed.stderr
