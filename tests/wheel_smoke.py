from __future__ import annotations

import asyncio
import hashlib
import io
import json
import os
import platform
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import tomllib
import venv
import zipfile
from collections.abc import Collection, Mapping
from compression import zstd
from dataclasses import dataclass
from pathlib import Path
from typing import BinaryIO, Literal, NoReturn, cast, overload, override

from packaging.tags import Tag, sys_tags
from packaging.utils import (
    InvalidWheelFilename,
    canonicalize_name,
    parse_wheel_filename,
)
from packaging.version import Version

REPOSITORY_ROOT = Path(__file__).resolve().parents[1]
COMMAND_TIMEOUT_SECONDS = 120
REPORT_BYTE_LIMIT = 256 * 1024 * 1024
REPORT_CHUNK_BYTES = 64 * 1024
DIAGNOSTIC_PREVIEW_LIMIT = 4096
_SMOKE_MANIFEST_CHUNK_BYTES = 64 * 1024
_SMOKE_MANIFEST_DELIMITER = re.compile(rb"[\r\n]")


@dataclass(frozen=True)
class WheelMetadata:
    requires_python: str
    requires_dist: list[str] | None
    license_expression: str
    project_urls: list[str] | None


EXPECTED_WHEEL_METADATA = WheelMetadata(
    requires_python=">=3.14,<3.16",
    requires_dist=None,
    license_expression="Elastic-2.0",
    project_urls=[
        "Changelog, https://github.com/HayaoSuzuki/hoimin/releases",
        "Issues, https://github.com/HayaoSuzuki/hoimin/issues",
        "Repository, https://github.com/HayaoSuzuki/hoimin",
    ],
)

ISOLATED_ENVIRONMENT_REMOVALS = ("PYTHONPATH", "PYTHONHOME", "VIRTUAL_ENV")
FIXTURE_SOURCE = "def add(left, right):\n    return left + right\n"
FIXTURE_TEST = (
    "from src.calc import add\n\n\ndef test_add():\n    assert add(2, 1) == 3\n"
)


def format_diagnostic_preview(value: str | bytes, *, quote_text: bool = False) -> str:
    """Render the selected ends of an output and count the omitted units."""
    render = repr if quote_text else str
    total = len(value)
    limit = DIAGNOSTIC_PREVIEW_LIMIT
    if total <= limit:
        return render(value)
    head_size = limit // 2
    tail_size = limit - head_size
    head = render(value[:head_size])
    tail = render(value[total - tail_size :])
    unit = "bytes" if isinstance(value, bytes) else "characters"
    return f"{head}\n... {total - limit} {unit} omitted ({total} total) ...\n{tail}"


class _BoundedOutput(asyncio.SubprocessProtocol):
    def __init__(self, limit: int) -> None:
        self.limit = limit
        self.buffers = {1: io.BytesIO(), 2: io.BytesIO()}
        self.finished: asyncio.Future[None] = asyncio.get_running_loop().create_future()
        self.transport: asyncio.SubprocessTransport
        self.overflow: int | None = None
        self.error: Exception | None = None

    @override
    def connection_made(self, transport: asyncio.BaseTransport) -> None:
        self.transport = cast("asyncio.SubprocessTransport", transport)

    @override
    def pipe_data_received(self, fd: int, data: bytes) -> None:
        if self.overflow is not None or self.error is not None:
            return
        buffer = self.buffers[fd]
        if buffer.tell() + len(data) > self.limit:
            self.overflow = fd
            self.transport.close()
            return
        buffer.write(data)

    @override
    def pipe_connection_lost(self, fd: int, exc: Exception | None) -> None:
        if (
            fd in self.buffers
            and exc is not None
            and self.error is None
            and self.overflow is None
        ):
            self.error = exc
            self.transport.close()

    @override
    def connection_lost(self, exc: Exception | None) -> None:
        if self.error is None:
            self.error = exc
        if not self.finished.done():
            self.finished.set_result(None)


async def _run_bounded(
    argv: list[str], *, cwd: Path, env: dict[str, str], output_limit: int
) -> subprocess.CompletedProcess[bytes]:
    loop = asyncio.get_running_loop()
    transport, protocol = await loop.subprocess_exec(
        lambda: _BoundedOutput(output_limit),
        *argv,
        cwd=cwd,
        env=env,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    try:
        await asyncio.wait_for(
            asyncio.shield(protocol.finished), COMMAND_TIMEOUT_SECONDS
        )
    except TimeoutError as error:
        raise subprocess.TimeoutExpired(
            argv,
            COMMAND_TIMEOUT_SECONDS,
            output=protocol.buffers[1].getvalue(),
            stderr=protocol.buffers[2].getvalue(),
        ) from error
    finally:
        # Closing the transport also closes pipes held open by descendants.
        transport.close()
        await protocol.finished
    if protocol.overflow is not None:
        stream = "stdout" if protocol.overflow == 1 else "stderr"
        msg = f"command {stream} exceeds the {output_limit}-byte output limit: {argv!r}"
        raise AssertionError(msg)
    if protocol.error is not None:
        raise protocol.error
    returncode = transport.get_returncode()
    assert returncode is not None
    return subprocess.CompletedProcess(
        argv, returncode, protocol.buffers[1].getvalue(), protocol.buffers[2].getvalue()
    )


@overload
def run(
    argv: list[str], *, cwd: Path, env: dict[str, str], text: Literal[True] = True
) -> subprocess.CompletedProcess[str]: ...


@overload
def run(
    argv: list[str],
    *,
    cwd: Path,
    env: dict[str, str],
    text: Literal[False],
    output_limit: int | None = None,
) -> subprocess.CompletedProcess[bytes]: ...


def run(
    argv: list[str],
    *,
    cwd: Path,
    env: dict[str, str],
    text: bool = True,
    output_limit: int | None = None,
) -> subprocess.CompletedProcess[str] | subprocess.CompletedProcess[bytes]:
    if output_limit is not None:
        assert not text, "bounded smoke capture requires binary output"
        completed = asyncio.run(
            _run_bounded(argv, cwd=cwd, env=env, output_limit=output_limit)
        )
    else:
        # Commands are assembled by this smoke helper from trusted local artifacts.
        completed = subprocess.run(  # noqa: S603
            argv,
            cwd=cwd,
            env=env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=text,
            shell=False,
            timeout=COMMAND_TIMEOUT_SECONDS,
            check=False,
        )
    assert completed.returncode == 0, (
        f"command failed ({completed.returncode}): {argv!r}\n"
        f"stdout:\n{format_diagnostic_preview(completed.stdout)}\n"
        f"stderr:\n{format_diagnostic_preview(completed.stderr)}"
    )
    # subprocess returns strings in text mode and bytes in binary mode.
    return cast(
        "subprocess.CompletedProcess[str] | subprocess.CompletedProcess[bytes]",
        completed,
    )


def assert_help_hides_python_option(
    completed: subprocess.CompletedProcess[str],
) -> None:
    assert "--python" not in completed.stdout, (
        "installed help unexpectedly exposes --python in stdout: "
        f"{format_diagnostic_preview(completed.stdout, quote_text=True)}"
    )
    assert "--python" not in completed.stderr, (
        "installed help unexpectedly exposes --python in stderr: "
        f"{format_diagnostic_preview(completed.stderr, quote_text=True)}"
    )


def _report_value_diagnostic(value: object) -> str:
    if isinstance(value, str):
        return format_diagnostic_preview(value, quote_text=True)
    if isinstance(value, dict):
        return f"JSON object (field count {len(value)})"
    if isinstance(value, list):
        return f"JSON array (item count {len(value)})"
    if isinstance(value, int) and value.bit_length() > DIAGNOSTIC_PREVIEW_LIMIT:
        return f"integer ({value.bit_length()} bits)"
    return repr(value)


class _ReportObject(dict[str, object]):
    """Remember repeated names for the fields the smoke projection checks."""

    def __init__(self, members: list[tuple[str, object]]) -> None:
        super().__init__()
        self._duplicates: set[str] = set()
        for name, value in members:
            if name in self:
                self._duplicates.add(name)
            self[name] = value

    def require_unique(self, *fields: str) -> None:
        for field in fields:
            assert field not in self._duplicates, (
                f"duplicate field in smoke report: {field!r}"
            )


def _require_report_fields(value: object, name: str, *fields: str) -> _ReportObject:
    message = f"smoke report {name} requires an object with {', '.join(fields)}"
    assert isinstance(value, _ReportObject), message
    value.require_unique(*fields)
    assert value.keys() == set(fields), message
    return value


def _unsigned_integer_below(value: object, limit: int) -> bool:
    return type(value) is int and 0 <= value < limit


def _assert_output_reference(value: object) -> None:
    output = _require_report_fields(
        value, "output reference", "token", "retained", "observed"
    )
    assert isinstance(output["token"], str), (
        "smoke report output reference requires a string token"
    )
    for field in ("retained", "observed"):
        assert _unsigned_integer_below(output[field], 2**64), (
            f"smoke report output reference requires a u64 {field} count"
        )


def _assert_execution_evidence(execution: _ReportObject) -> None:
    _assert_output_reference(execution["output"])
    elapsed = _require_report_fields(
        execution["elapsed"], "elapsed time", "secs", "nanos"
    )
    assert _unsigned_integer_below(elapsed["secs"], 2**64), (
        "smoke report elapsed time requires u64 seconds"
    )
    assert _unsigned_integer_below(elapsed["nanos"], 1_000_000_000), (
        "smoke report elapsed time requires unsigned nanoseconds below one second"
    )


_MUTATION_STATUSES = (
    "killed",
    "survived",
    "timeout",
    "out_of_memory",
    "process_limit",
    "error",
    "not_run",
)
_NON_EXIT_STATUSES = {
    "Timeout": "timeout",
    "OutOfMemory": "out_of_memory",
    "ProcessLimit": "process_limit",
    "Cancelled": "not_run",
}


def _process_termination(value: object) -> str | int:
    if isinstance(value, str):
        assert value in _NON_EXIT_STATUSES, (
            "smoke report termination requires a valid termination name"
        )
        return value
    exit_code = _require_report_fields(value, "termination", "Exit")["Exit"]
    invalid_exit = "smoke report termination requires a signed 32-bit Exit code"
    assert type(exit_code) is int, invalid_exit
    assert -(2**31) <= exit_code < 2**31, invalid_exit
    return exit_code


def _assert_resource_mode(value: object) -> None:
    assert value in ("hard", "best_effort"), (
        "smoke report requires a valid resource mode"
    )


def _assert_resource_control(event: _ReportObject) -> None:
    event.require_unique("resource_control")
    control = _require_report_fields(
        event.get("resource_control"), "resource control", "mode", "mechanism"
    )
    _assert_resource_mode(control["mode"])
    assert isinstance(control["mechanism"], str), (
        "smoke report resource control requires a string mechanism"
    )


def _assert_baseline(event: _ReportObject) -> None:
    event.require_unique("termination", "elapsed_ms", "resource_mode", "output")
    assert event.keys() == {
        "kind",
        "schema_version",
        "sequence",
        "run_id",
        "termination",
        "elapsed_ms",
        "resource_mode",
        "output",
    }, "smoke report baseline requires exactly its published fields"
    assert _process_termination(event["termination"]) == 0, (
        "smoke report baseline did not exit successfully"
    )
    assert _unsigned_integer_below(event["elapsed_ms"], 2**64), (
        "smoke report baseline elapsed milliseconds must be a u64"
    )
    _assert_resource_mode(event["resource_mode"])
    _assert_output_reference(event["output"])


def _mutation_status(outcome: object) -> str:
    if outcome == "not_run":
        return "not_run"
    assert isinstance(outcome, _ReportObject), (
        "smoke report outcome requires not_run or an executed or reused object"
    )
    outcome.require_unique("executed", "reused")
    assert outcome.keys() in ({"executed"}, {"reused"}), (
        "smoke report outcome requires a single executed or reused variant"
    )

    if "reused" in outcome:
        reuse = _require_report_fields(outcome["reused"], "reused outcome", "status")
        status = reuse["status"]
        invalid_status = (
            "smoke report reused outcome requires a killed or survived status"
        )
        assert isinstance(status, str), invalid_status
        assert status in ("killed", "survived"), invalid_status
        return status

    execution = _require_report_fields(
        outcome["executed"],
        "execution",
        "termination",
        "output_state",
        "output",
        "elapsed",
    )
    _assert_execution_evidence(execution)
    output_state = execution["output_state"]
    assert output_state in ("complete", "close_timed_out"), (
        "smoke report execution requires a valid output_state"
    )
    termination = _process_termination(execution["termination"])
    if isinstance(termination, str):
        status = _NON_EXIT_STATUSES[termination]
    else:
        status = "survived" if termination == 0 else "killed"
    return "error" if output_state == "close_timed_out" else status


def _assert_summary_counts(
    summary: _ReportObject, status_counts: dict[str, int], decidable: int
) -> None:
    summary.require_unique("counts")
    inconclusive = sum(status_counts.values()) - decidable
    counts = _require_report_fields(
        summary.get("counts"),
        "summary counts",
        *_MUTATION_STATUSES,
        "inconclusive",
        "score",
    )
    for status, expected in {**status_counts, "inconclusive": inconclusive}.items():
        reported = counts[status]
        assert type(reported) is int, (
            f"smoke report summary counts require an integer {status}"
        )
        assert reported == expected, (
            f"smoke report summary counts do not match mutant outcomes for {status}: "
            f"expected {expected}, got {_report_value_diagnostic(reported)}"
        )
    score = counts["score"]
    invalid_score = "smoke report summary score does not match mutant outcomes"
    assert type(score) in (int, float), invalid_score
    assert score == status_counts["killed"] / decidable, invalid_score
    assert inconclusive == 0, "smoke report completed run contains inconclusive mutants"


def _parse_report_integer(spelling: str) -> int | float:
    # serde_json decodes the token -0 as a floating-point value.
    return -0.0 if spelling == "-0" else int(spelling)


def _reject_report_constant(spelling: str) -> NoReturn:
    msg = f"invalid JSON constant {spelling}"
    raise json.JSONDecodeError(msg, spelling, 0)


_REPORT_EVENT_KINDS = (
    "run_started",
    "baseline_finished",
    "mutant_started",
    "mutant_finished",
    "diagnostic",
    "run_finished",
)


def _report_mutant_identity(
    fields: _ReportObject, id_field: str, sequence_field: str
) -> tuple[str, int]:
    fields.require_unique(id_field, sequence_field)
    mutant_id = fields.get(id_field)
    sequence = fields.get(sequence_field)
    assert isinstance(mutant_id, str), (
        "smoke report lifecycle requires a string mutant ID"
    )
    invalid_sequence = "smoke report lifecycle requires a u64 mutant sequence"
    assert type(sequence) is int, invalid_sequence
    assert 0 <= sequence < 2**64, invalid_sequence
    return mutant_id, sequence


def _assert_report_lifecycle(events: list[_ReportObject]) -> None:
    schema_path = (
        REPOSITORY_ROOT / "docs/user/reference/json-schema/run-event.schema.json"
    )
    schema = json.loads(schema_path.read_text(encoding="utf-8"))
    expected_version = schema["$defs"]["schemaVersion"]["const"]
    run_id = events[0].get("run_id")
    assert isinstance(run_id, str), "smoke report lifecycle requires a string run ID"
    previous_sequence = -1
    baseline_seen = False
    seen: dict[str, int] = {}
    active: set[str] = set()
    for index, event in enumerate(events):
        event.require_unique("run_id", "schema_version", "sequence")
        assert event.get("run_id") == run_id, (
            "smoke report lifecycle contains a different run ID"
        )
        schema_version = event.get("schema_version")
        invalid_version = (
            f"smoke report lifecycle requires schema version {expected_version}"
        )
        assert type(schema_version) is int, invalid_version
        assert schema_version == expected_version, invalid_version
        sequence = event.get("sequence")
        invalid_sequence = "smoke report lifecycle requires a u64 event sequence"
        assert type(sequence) is int, invalid_sequence
        assert 0 <= sequence < 2**64, invalid_sequence
        assert sequence > previous_sequence, (
            "smoke report lifecycle sequence must strictly increase"
        )
        previous_sequence = sequence
        kind = event.get("kind")
        assert kind in _REPORT_EVENT_KINDS, (
            "smoke report lifecycle has an unknown event kind: "
            f"{_report_value_diagnostic(kind)}"
        )
        if kind == "run_started":
            assert index == 0, "smoke report lifecycle contains repeated run_started"
            _assert_resource_control(event)
        elif kind == "baseline_finished":
            assert not baseline_seen, (
                "smoke report lifecycle contains a second baseline"
            )
            baseline_seen = True
            _assert_baseline(event)
        elif kind == "mutant_started":
            assert baseline_seen, (
                "smoke report lifecycle requires a baseline before mutants"
            )
            mutant_id, mutant_sequence = _report_mutant_identity(
                event, "mutant_id", "mutant_sequence"
            )
            assert mutant_id not in seen, (
                "smoke report lifecycle repeats a mutant start"
            )
            seen[mutant_id] = mutant_sequence
            active.add(mutant_id)
        elif kind == "mutant_finished":
            event.require_unique("candidate")
            candidate = event.get("candidate")
            assert isinstance(candidate, _ReportObject), (
                "smoke report lifecycle requires a candidate object"
            )
            mutant_id, mutant_sequence = _report_mutant_identity(
                candidate, "id", "sequence"
            )
            assert mutant_id in active, (
                "smoke report lifecycle finishes a mutant without an active start"
            )
            assert seen[mutant_id] == mutant_sequence, (
                "smoke report lifecycle changes a mutant sequence"
            )
            active.remove(mutant_id)
        elif kind == "run_finished":
            assert index == len(events) - 1, (
                "smoke report lifecycle contains events after run_finished"
            )
            assert not active, "smoke report lifecycle ends with active mutants"


def assert_mutation_result(output: str) -> None:
    # Split only physical record endings so Unicode separators inside JSON stay intact.
    # Only spaces and tabs can fill an otherwise blank record.
    events = [
        json.loads(
            line,
            object_pairs_hook=_ReportObject,
            parse_int=_parse_report_integer,
            parse_constant=_reject_report_constant,
        )
        for line in re.split(r"[\r\n]", output)
        if line.strip(" \t")
    ]
    assert events, "mutation run produced no events"
    for event in events:
        assert isinstance(event, _ReportObject), "mutation run requires JSON objects"
        event.require_unique("kind")
    assert events[0].get("kind") == "run_started", (
        "mutation run requires an initial run_started event"
    )
    summary = events[-1]
    assert summary.get("kind") == "run_finished", (
        "mutation run requires a final run_finished event"
    )
    _assert_report_lifecycle(events)
    summary.require_unique("complete", "exit_code")
    complete = summary.get("complete")
    assert complete is True, (
        "mutation run did not complete successfully: "
        f"complete={_report_value_diagnostic(complete)}"
    )
    exit_code = summary.get("exit_code")
    assert type(exit_code) is int, (
        "mutation run exit_code must be an integer: "
        f"{_report_value_diagnostic(exit_code)}"
    )
    assert exit_code == 0, (
        "mutation run returned an unsuccessful summary: "
        f"exit_code={_report_value_diagnostic(exit_code)}"
    )
    mutants = [event for event in events if event.get("kind") == "mutant_finished"]
    assert mutants, "mutation run produced no mutants"
    status_counts = dict.fromkeys(_MUTATION_STATUSES, 0)
    for mutant in mutants:
        mutant.require_unique("outcome", "status", "resource_mode")
        _assert_resource_mode(mutant.get("resource_mode"))
        status = _mutation_status(mutant["outcome"])
        reported = mutant.get("status")
        assert reported == status, (
            "smoke report mutant status does not match its outcome: "
            f"expected {status!r}, got {_report_value_diagnostic(reported)}"
        )
        status_counts[status] += 1
    decidable = status_counts["killed"] + status_counts["survived"]
    assert decidable, f"mutation run had no killed or survived mutant: {status_counts}"
    _assert_summary_counts(summary, status_counts, decidable)


def _open_regular_smoke_input(path: str, flags: int) -> int:
    descriptor = os.open(path, flags | getattr(os, "O_NONBLOCK", 0))
    try:
        is_regular = stat.S_ISREG(os.fstat(descriptor).st_mode)
    except BaseException:
        os.close(descriptor)
        raise
    if not is_regular:
        os.close(descriptor)
        msg = f"smoke input must be a regular file: {path}"
        raise ValueError(msg)
    return descriptor


def assert_saved_report(
    stream: BinaryIO, stdout: bytes, *, snapshot: BinaryIO | None = None
) -> None:
    """Check one frame against stdout and optionally preserve the checked bytes."""
    assert len(stdout) <= REPORT_BYTE_LIMIT, "saved report stdout exceeds the limit"
    decoder = zstd.ZstdDecompressor(
        options={zstd.DecompressionParameter.window_log_max: 23},
    )
    data = stream.read(4)
    assert data == b"\x28\xb5\x2f\xfd", "saved report has no Zstandard frame"
    if snapshot is not None:
        snapshot.write(data)
    stored = len(data)
    offset = 0
    while True:
        try:
            chunk = decoder.decompress(
                data, min(REPORT_CHUNK_BYTES, len(stdout) - offset + 1)
            )
        except zstd.ZstdError as error:
            msg = "saved report has an invalid Zstandard frame"
            raise AssertionError(msg) from error
        assert chunk == stdout[offset : offset + len(chunk)], (
            "saved report differs from stdout"
        )
        offset += len(chunk)
        if decoder.eof:
            assert not decoder.unused_data, "saved report has trailing bytes"
            assert not stream.read(1), "saved report has trailing bytes"
            assert offset == len(stdout), "saved report ends before stdout"
            return
        data = b""
        if decoder.needs_input:
            data = stream.read(min(REPORT_CHUNK_BYTES, REPORT_BYTE_LIMIT - stored + 1))
            assert data, "saved report has a truncated frame"
            stored += len(data)
            assert stored <= REPORT_BYTE_LIMIT, "saved report exceeds the stored limit"
            if snapshot is not None:
                snapshot.write(data)
        else:
            assert chunk, "saved report decoder did not make progress"


def _assert_report_readback(report_paths: list[str], output: bytes) -> None:
    result = json.loads(
        output,
        object_pairs_hook=_ReportObject,
        parse_constant=_reject_report_constant,
    )
    message = "smoke report readback requires two usable inputs from the saved snapshot"
    assert isinstance(result, _ReportObject), message
    result.require_unique("inputs")
    inputs = result.get("inputs")
    assert isinstance(inputs, list), message
    assert len(inputs) == len(report_paths), message
    for expected_path, entry in zip(report_paths, inputs, strict=True):
        item = _require_report_fields(
            entry, "readback input", "source", "usable", "reason"
        )
        assert item["source"] == expected_path, message
        assert item["usable"] is True, message
        assert item["reason"] is None, message


def is_compatible_wheel(
    wheel: Path,
    system: str,
    machine: str,
    *,
    supported_tags: Collection[Tag] | None = None,
) -> bool:
    try:
        _, _, _, tags = parse_wheel_filename(wheel.name)
    except InvalidWheelFilename:
        return False
    runtime_tags = (
        frozenset(sys_tags()) if supported_tags is None else frozenset(supported_tags)
    )
    platforms = {tag.platform for tag in tags & runtime_tags}
    normalized_machine = machine.lower()
    if system == "win32":
        return normalized_machine in {"amd64", "x86_64"} and "win_amd64" in platforms
    if system.startswith("linux"):
        return normalized_machine in {"amd64", "x86_64"} and any(
            platform_tag.endswith("_x86_64")
            and platform_tag.startswith(("linux_", "manylinux", "musllinux"))
            for platform_tag in platforms
        )
    if system == "darwin":
        return normalized_machine == "arm64" and any(
            platform_tag.startswith("macosx_") and platform_tag.endswith("_arm64")
            for platform_tag in platforms
        )
    return False


def project_identity() -> tuple[str, Version]:
    document = tomllib.loads(
        (REPOSITORY_ROOT / "pyproject.toml").read_text(encoding="utf-8")
    )
    project = document["project"]
    return canonicalize_name(project["name"]), Version(project["version"])


# Keep each wheel identity and platform constraint explicit at call sites.
def select_compatible_wheel(  # noqa: PLR0913
    wheels: list[Path],
    *,
    system: str,
    machine: str,
    expected_name: str,
    expected_version: str | Version,
    supported_tags: Collection[Tag] | None = None,
) -> Path:
    normalized_name = canonicalize_name(expected_name)
    version = (
        Version(expected_version)
        if isinstance(expected_version, str)
        else expected_version
    )
    compatible = []
    for wheel in wheels:
        try:
            name, candidate_version, _, _ = parse_wheel_filename(wheel.name)
        except InvalidWheelFilename:
            continue
        if (
            name == normalized_name
            and candidate_version == version
            and is_compatible_wheel(
                wheel,
                system,
                machine,
                supported_tags=supported_tags,
            )
        ):
            compatible.append(wheel)
    names = [wheel.name for wheel in wheels]
    assert compatible, (
        f"no current compatible wheel for {normalized_name} {version} on "
        f"{system}/{machine}: {names}"
    )
    assert len(compatible) == 1, (
        f"multiple current compatible wheels for {normalized_name} {version} on "
        f"{system}/{machine}: {[wheel.name for wheel in compatible]}"
    )
    return compatible[0]


def wheel_path(
    *,
    environment: Mapping[str, str],
    wheel_directory: Path,
    system: str,
    machine: str,
    supported_tags: Collection[Tag] | None = None,
) -> Path:
    override = environment.get("HOIMIN_WHEEL")
    if bool(override):
        wheel = Path(override).resolve()
        assert wheel.is_file(), f"HOIMIN_WHEEL does not exist: {wheel}"
        expected_name, expected_version = project_identity()
        return select_compatible_wheel(
            [wheel],
            system=system,
            machine=machine,
            expected_name=expected_name,
            expected_version=expected_version,
            supported_tags=supported_tags,
        )
    wheels = sorted(wheel_directory.glob("hoimin-*.whl"))
    assert wheels, "build a wheel first with uv run maturin build --release"
    expected_name, expected_version = project_identity()
    return select_compatible_wheel(
        wheels,
        system=system,
        machine=machine,
        expected_name=expected_name,
        expected_version=expected_version,
        supported_tags=supported_tags,
    )


def read_smoke_manifest(stream: BinaryIO, expected_row: bytes) -> tuple[str, bool]:
    """Hash the entire manifest and match an exact nonempty line."""
    digest = hashlib.sha256()
    # A mismatched row stays ineligible until the next delimiter.
    matched: int | None = 0
    listed = False

    def advance(piece: bytes) -> int | None:
        if matched is None or not expected_row.startswith(piece, matched):
            return None
        return matched + len(piece)

    while chunk := stream.read(_SMOKE_MANIFEST_CHUNK_BYTES):
        digest.update(chunk)
        if listed:
            continue
        start = 0
        # Treating CRLF as two delimiters adds only an empty row.
        for delimiter in _SMOKE_MANIFEST_DELIMITER.finditer(chunk):
            if advance(chunk[start : delimiter.start()]) == len(expected_row):
                listed = True
                break
            matched = 0
            start = delimiter.end()
        if not listed:
            matched = advance(chunk[start:])
    return digest.hexdigest(), listed or matched == len(expected_row)


def snapshot_artifact(
    source: Path, private_directory: Path, *, manifest_sha256: str | None
) -> tuple[Path, str]:
    artifact = private_directory / source.name
    with (
        open(source, "rb", opener=_open_regular_smoke_input) as stream,
        artifact.open("xb") as snapshot,
    ):
        shutil.copyfileobj(stream, snapshot)
    with artifact.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    if manifest_sha256 is not None:
        with open(
            source.parent / "SHA256SUMS", "rb", opener=_open_regular_smoke_input
        ) as stream:
            try:
                expected_row = f"{digest}  {artifact.name}".encode()
            except UnicodeEncodeError:
                # A bad manifest digest takes precedence over an unencodable filename.
                manifest_digest = hashlib.file_digest(stream, "sha256").hexdigest()
                if manifest_digest == manifest_sha256:
                    raise
                listed = False
            else:
                manifest_digest, listed = read_smoke_manifest(stream, expected_row)
        if manifest_digest != manifest_sha256:
            msg = "SHA256SUMS differs from the validation job's manifest"
            raise ValueError(msg)
        if not listed:
            msg = f"smoke artifact differs from the verified manifest: {artifact.name}"
            raise ValueError(msg)
    return artifact, digest


def wheel_metadata(wheel: Path) -> WheelMetadata:
    # Resolve the checkout helper only once the standalone script has found a wheel.
    if str(REPOSITORY_ROOT) not in sys.path:
        sys.path.insert(0, str(REPOSITORY_ROOT))
    from tools.wheel_metadata import read_metadata  # noqa: PLC0415

    with zipfile.ZipFile(wheel) as archive:
        metadata_files = sorted(
            name for name in archive.namelist() if name.endswith(".dist-info/METADATA")
        )
        assert len(metadata_files) == 1, (
            f"expected exactly one METADATA member in {wheel}: {metadata_files}"
        )
        parsed = read_metadata(archive, metadata_files[0])

    requires_python = parsed.get_all("Requires-Python", [])
    license_expression = parsed.get_all("License-Expression", [])
    assert len(requires_python) == 1, (
        f"expected exactly one Requires-Python in {wheel}: {requires_python!r}"
    )
    assert len(license_expression) == 1, (
        f"expected exactly one License-Expression in {wheel}: {license_expression!r}"
    )
    return WheelMetadata(
        requires_python=requires_python[0],
        requires_dist=parsed.get_all("Requires-Dist"),
        license_expression=license_expression[0],
        project_urls=parsed.get_all("Project-URL"),
    )


def _python_specifiers(value: str) -> list[str]:
    return sorted(value.replace(" ", "").split(","))


def validate_wheel_metadata(metadata: WheelMetadata) -> None:
    assert _python_specifiers(metadata.requires_python) == _python_specifiers(
        EXPECTED_WHEEL_METADATA.requires_python
    ), f"unexpected Requires-Python: {metadata.requires_python!r}"
    assert metadata.requires_dist == EXPECTED_WHEEL_METADATA.requires_dist, (
        f"unexpected Requires-Dist: {metadata.requires_dist!r}"
    )
    assert metadata.license_expression == EXPECTED_WHEEL_METADATA.license_expression, (
        f"unexpected License-Expression: {metadata.license_expression!r}"
    )
    assert metadata.project_urls == EXPECTED_WHEEL_METADATA.project_urls, (
        f"unexpected Project-URL: {metadata.project_urls!r}"
    )


def environment_python(root: Path, *, is_windows: bool) -> Path:
    return root / ("Scripts/python.exe" if is_windows else "bin/python")


def environment_hoimin(root: Path, *, is_windows: bool) -> Path:
    return root / ("Scripts/hoimin.exe" if is_windows else "bin/hoimin")


def isolated_environment(source: Mapping[str, str]) -> dict[str, str]:
    environment = dict(source)
    for name in ISOLATED_ENVIRONMENT_REMOVALS:
        environment.pop(name, None)
    environment["PYTHONNOUSERSITE"] = "1"
    return environment


def write_fixture(root: Path) -> Path:
    source = root / "src"
    tests = root / "tests"
    source.mkdir(parents=True)
    tests.mkdir()
    (source / "__init__.py").write_text("", encoding="utf-8")
    target = source / "calc.py"
    target.write_text(FIXTURE_SOURCE, encoding="utf-8")
    (tests / "test_calc.py").write_text(FIXTURE_TEST, encoding="utf-8")
    return target


def require_smoke_assertions() -> None:
    if not __debug__:
        msg = "artifact smoke requires Python assertions. Disable Python optimization."
        raise RuntimeError(msg)


def exercise_cli(
    executable: Path, python: Path, fixture: Path, expected_version: str
) -> None:
    require_smoke_assertions()
    executable = executable.resolve(strict=True)
    # A venv's interpreter may be a symlink: resolving it would escape that venv
    # and lose its installed pytest. Keep the absolute invocation path instead.
    python = python.absolute()
    assert python.is_file(), python
    environment = isolated_environment(os.environ)
    fixture.mkdir(parents=True)
    version = run([str(executable), "--version"], cwd=fixture, env=environment)
    actual_version = (version.stdout + version.stderr).strip()
    assert actual_version.startswith("hoimin "), actual_version
    # Rust preview versions use -dev.N; Python wheel metadata uses .devN.
    assert Version(actual_version.removeprefix("hoimin ")) == Version(
        expected_version
    ), (
        actual_version,
        expected_version,
    )
    help_result = run([str(executable), "--help"], cwd=fixture, env=environment)
    assert_help_hides_python_option(help_result)
    target = write_fixture(fixture)
    original = hashlib.sha256(target.read_bytes()).digest()
    report = fixture / "run.jsonl.zst"
    completed = run(
        [
            str(executable),
            "run",
            "--root",
            str(fixture),
            "--source",
            "src",
            "--file",
            "src/calc.py",
            "--max-mutants",
            "16",
            "--max-candidates",
            "64",
            "--total-timeout",
            "60000",
            "--allow-best-effort-memory",
            "--report-out",
            str(report),
            "--",
            str(python),
            "-m",
            "pytest",
            "-q",
        ],
        cwd=fixture,
        env=environment,
        text=False,
        output_limit=REPORT_BYTE_LIMIT,
    )
    assert b"--python" not in completed.stdout
    with tempfile.TemporaryDirectory(prefix="hoimin-smoke-report-") as directory:
        snapshot = Path(directory).absolute() / report.name
        # The opener adds nonblocking mode and validates the descriptor used for reads.
        with (
            open(report, "rb", opener=_open_regular_smoke_input) as stream,
            snapshot.open("xb") as copy,
        ):
            assert_saved_report(stream, completed.stdout, snapshot=copy)
        assert_mutation_result(completed.stdout.decode("utf-8"))
        # Progress takes two input paths. Its normal reader opens and checks both.
        report_paths = [str(snapshot), str(snapshot)]
        progress = run(
            [str(executable), "progress", *report_paths],
            cwd=fixture,
            env=environment,
            text=False,
            output_limit=REPORT_BYTE_LIMIT,
        )
        _assert_report_readback(report_paths, progress.stdout)
    assert hashlib.sha256(target.read_bytes()).digest() == original
    assert "PYTHONPATH" not in environment


def main() -> int:
    require_smoke_assertions()
    source = wheel_path(
        environment=os.environ,
        wheel_directory=REPOSITORY_ROOT / "target" / "wheels",
        system=sys.platform,
        machine=platform.machine().lower(),
    )
    with tempfile.TemporaryDirectory(
        prefix="hoimin-wheel-smoke-"
    ) as temporary_directory:
        temporary_root = Path(temporary_directory)
        wheel, digest = snapshot_artifact(
            source,
            temporary_root,
            manifest_sha256=os.environ.get("VALIDATED_MANIFEST_SHA256"),
        )
        validate_wheel_metadata(wheel_metadata(wheel))
        environment = isolated_environment(os.environ)
        is_windows = os.name == "nt"

        if abi_report := os.environ.get("HOIMIN_WHEEL_ABI_REPORT", ""):
            abi = run(
                ["auditwheel", "show", str(wheel)], cwd=temporary_root, env=environment
            )
            Path(abi_report).write_text(abi.stdout, encoding="utf-8")

        distribution_help = run(
            [
                "uvx",
                "--python",
                sys.executable,
                "--from",
                str(wheel),
                "hoimin",
                "--help",
            ],
            cwd=temporary_root,
            env=environment,
        )
        assert_help_hides_python_option(distribution_help)

        environment_root = temporary_root / "environment"
        venv.EnvBuilder(with_pip=True, clear=True).create(environment_root)
        python = environment_python(environment_root, is_windows=is_windows)
        run(
            [
                str(python),
                "-m",
                "pip",
                "install",
                "--disable-pip-version-check",
                str(wheel),
                "pytest>=9,<10",
            ],
            cwd=temporary_root,
            env=environment,
        )
        executable = environment_hoimin(environment_root, is_windows=is_windows)
        version = str(project_identity()[1])
        exercise_cli(executable, python, temporary_root / "project", version)
        if bool(report := os.environ.get("HOIMIN_SMOKE_REPORT")):
            Path(report).write_text(
                json.dumps(
                    {
                        "wheel": wheel.name,
                        "sha256": digest,
                        "version": version,
                        "system": platform.platform(),
                        "machine": platform.machine(),
                        "python": platform.python_version(),
                        "libc": platform.libc_ver(),
                    },
                    indent=2,
                )
                + "\n",
                encoding="utf-8",
            )

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
