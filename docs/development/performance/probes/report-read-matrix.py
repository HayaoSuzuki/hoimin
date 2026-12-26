"""Measure macOS progress and review reads of complete reports from hoimin verify."""

import argparse
import contextlib
import hashlib
import json
import os
import platform
import shutil
import signal
import subprocess
import tempfile
import time
from pathlib import Path

SIZES = (256, 1024, 4096)
AGGREGATE_CANDIDATES = 5632
MAX_INPUTS = 128
OPTIONAL_ATTEMPTS = 64
OPTIONAL_BYTES = 512 * 1024**2
REQUIRED_BYTES = 2 * 1024**3
PROGRESS_FILE_BYTES = 256 * 1024**2
REVIEW_FILE_BYTES = 64 * 1024**2
JSONL_LINE_BYTES = 16 * 1024**2
PROGRESS_RETAINED_BYTES = 128 * 1024**2
CANDIDATE_LIMIT = 100_000
SAMPLES = 5


def invoke(argv, root, stdout, timeout, *, expected_exit=0):
    stderr = stdout.with_suffix(".stderr")
    env = dict(os.environ, LC_ALL="C")
    env.pop("RUST_LOG", None)
    with stdout.open("wb") as out, stderr.open("wb") as err:
        started = time.perf_counter_ns()
        with subprocess.Popen(
            argv, cwd=root, env=env, stdout=out, stderr=err, start_new_session=True
        ) as process:
            deadline = started + timeout * 1_000_000_000
            while True:
                pid, status, usage = os.wait4(process.pid, os.WNOHANG)
                if pid:
                    process.returncode = os.waitstatus_to_exitcode(status)
                    break
                if time.perf_counter_ns() >= deadline:
                    with contextlib.suppress(ProcessLookupError):
                        os.killpg(process.pid, signal.SIGKILL)
                    process.wait()
                    raise subprocess.TimeoutExpired(argv, timeout)
                time.sleep(0.001)
            elapsed_ms = (time.perf_counter_ns() - started) / 1e6
    diagnostics = stderr.read_text()
    if process.returncode != expected_exit:
        raise RuntimeError(f"{argv} exited {process.returncode}: {diagnostics}")
    return (
        {
            "wall_ms": elapsed_ms,
            "cpu_ms": (usage.ru_utime + usage.ru_stime) * 1000,
            "peak_rss_bytes": usage.ru_maxrss,
        },
        diagnostics,
    )


def generate(binary, directory, count, timeout, *, selected=None):
    selected = count if selected is None else selected
    root = directory / "project"
    root.mkdir()
    source = "".join(f"value_{index:05} = 1 + 2\n" for index in range(count))
    (root / "sample.py").write_text(source)
    plan = directory / "plan.json"
    invoke(
        [
            binary,
            "plan",
            "--root",
            ".",
            "--file",
            "sample.py",
            "--operators",
            "binary_add_sub",
            "--jobs",
            "4",
            "--max-candidates",
            str(count + 1),
            "--max-mutants",
            str(count),
            "--allow-best-effort-memory",
            "--min-free-space",
            "1B",
            "--total-timeout",
            str(timeout * 1000),
            "--",
            "/usr/bin/true",
        ],
        root,
        plan,
        20,
    )
    assert len(json.loads(plan.read_bytes())["candidates"]) == count
    report = directory / "report.zst"
    live = directory / "live.jsonl"
    invoke(
        [binary, "verify", plan, "--top", str(selected), "--report-out", report],
        root,
        live,
        timeout + 30,
    )
    with live.open("rb") as events:
        summary = json.loads(
            next(line for line in events if b'"kind":"run_finished"' in line)
        )
    assert summary["complete"] and summary["counts"]["survived"] == selected
    return root, plan, report, live.stat().st_size


def measure(binary, count, *, aggregate=False):
    with tempfile.TemporaryDirectory(prefix="hoimin-report-read-") as scratch:
        directory = Path(scratch)
        root, plan, report, decoded_bytes = generate(
            binary, directory, count, 300 if aggregate else 120
        )
        stored_bytes = report.stat().st_size
        reports = [report]
        for index in range(1, MAX_INPUTS if aggregate else 4):
            copy = directory / f"copy-{index}.zst"
            shutil.copyfile(report, copy)
            reports.append(copy)
        if aggregate:
            modes = {
                "progress_sixteen": ["progress", *reports[:16]],
                "progress_max_inputs": ["progress", *reports],
            }
        else:
            modes = {
                "progress_two": ["progress", *reports[:2]],
                "progress_four": ["progress", *reports],
                "review_list": [
                    "review",
                    "list",
                    plan,
                    "--report",
                    report,
                    "--store",
                    directory / "reviews.sqlite3",
                ],
            }
        confirmations = {}
        measurements = {mode: [] for mode in modes}
        for sample in range(SAMPLES + 1):
            for mode, args in modes.items():
                stdout = directory / f"{mode}.json"
                usage, stderr = invoke([binary, *args], root, stdout, 20)
                value = json.loads(stdout.read_bytes())
                if mode == "review_list":
                    rows = value["candidates"]
                    assert len(rows) == count
                    assert all(row["execution"]["status"] == "survived" for row in rows)
                else:
                    inputs = len(args) - 1
                    assert len(value["inputs"]) == inputs
                    assert all(row["usable"] for row in value["inputs"])
                    assert [pair["common"] for pair in value["comparisons"]] == [
                        count
                    ] * (inputs - 1)
                    expected = min(
                        inputs - 1,
                        OPTIONAL_ATTEMPTS,
                        OPTIONAL_BYTES // (2 * stored_bytes),
                        OPTIONAL_BYTES // (2 * decoded_bytes),
                    )
                    assert stderr.count("identical bytes") == expected
                    confirmations[mode] = expected
                if sample:
                    measurements[mode].append(usage)
        if aggregate:
            assert confirmations["progress_max_inputs"] < OPTIONAL_ATTEMPTS
            stdout = directory / "too-many.json"
            _, stderr = invoke(
                [binary, "progress", directory / "missing.zst", *reports],
                root,
                stdout,
                20,
                expected_exit=2,
            )
            assert "progress accepts at most 128 report paths" in stderr
            assert not stdout.stat().st_size
        return {
            "candidates": count,
            "stored_bytes": stored_bytes,
            "decoded_bytes": decoded_bytes,
            "duplicate_confirmations": confirmations,
            "samples": measurements,
        }


def archive_at_length(report, decoded_bytes, unit, length):
    directory = report.parent
    path = directory / f"{unit}-{length}.zst"
    if unit == "stored":
        shutil.copyfile(report, path)
        with path.open("r+b") as archive:
            payload_bytes = length - archive.seek(0, os.SEEK_END) - 8
            # A skippable frame carries padding without producing JSONL.
            archive.write(b"\x50\x2a\x4d\x18")
            archive.write(payload_bytes.to_bytes(4, "little"))
            archive.truncate(length)
        assert path.stat().st_size == length
    else:
        plain = directory / "with-blank-lines.jsonl"
        shutil.copyfile(directory / "live.jsonl", plain)
        with plain.open("ab") as stream:
            remaining = length - decoded_bytes
            while remaining:
                line_bytes = min(remaining, JSONL_LINE_BYTES)
                stream.write(b" " * (line_bytes - 1))
                stream.write(b"\n")
                remaining -= line_bytes
        assert plain.stat().st_size == length
        invoke(["zstd", "-q", "-c", plain], directory, path, 20)
    return path


def measure_required_byte_limits(binary):
    with tempfile.TemporaryDirectory(prefix="hoimin-report-budget-") as scratch:
        directory = Path(scratch)
        root, _, report, decoded_bytes = generate(binary, directory, 1, 20)
        file_bytes = REQUIRED_BYTES // MAX_INPUTS
        observations = []
        for unit in ("stored", "decoded"):
            exact = archive_at_length(report, decoded_bytes, unit, file_bytes)
            over = archive_at_length(report, decoded_bytes, unit, file_bytes + 1)
            other_bytes = decoded_bytes if unit == "stored" else over.stat().st_size
            assert MAX_INPUTS * other_bytes < REQUIRED_BYTES
            result = directory / "progress.json"
            # Both files qualify alone; only their accumulated length can fail.
            invoke([binary, "progress", exact, over], root, result, 20)
            control = json.loads(result.read_bytes())
            assert all(row["usable"] for row in control["inputs"])
            assert control["comparisons"][0]["common"] == 1

            prefix = [exact] * (MAX_INPUTS - 1)
            accepted, _ = invoke([binary, "progress", *prefix, exact], root, result, 45)
            value = json.loads(result.read_bytes())
            assert len(value["inputs"]) == MAX_INPUTS
            assert all(row["usable"] for row in value["inputs"])
            assert [pair["common"] for pair in value["comparisons"]] == [1] * (
                MAX_INPUTS - 1
            )

            refused, diagnostic = invoke(
                [binary, "progress", *prefix, over], root, result, 45, expected_exit=2
            )
            assert str(over) in diagnostic
            assert f"progress {unit} byte budget exceeded" in diagnostic
            assert not result.stat().st_size
            observations.append(
                {
                    "unit": unit,
                    "required_limit_bytes": REQUIRED_BYTES,
                    "exact": accepted,
                    "one_over": refused,
                }
            )
        return observations


def measure_file_byte_limits(binary):
    with tempfile.TemporaryDirectory(prefix="hoimin-report-file-budget-") as scratch:
        directory = Path(scratch)
        root, plan, report, decoded_bytes = generate(binary, directory, 1, 20)
        control = archive_at_length(report, decoded_bytes, "decoded", decoded_bytes + 1)
        store = directory / "reviews.sqlite3"
        readers = (
            (
                "review",
                REVIEW_FILE_BYTES,
                ["review", "list", plan, "--store", store, "--report"],
            ),
            ("progress", PROGRESS_FILE_BYTES, ["progress", control]),
        )
        observations = []
        for reader, limit, args in readers:
            for unit in ("stored", "decoded"):
                exact = archive_at_length(report, decoded_bytes, unit, limit)
                over = archive_at_length(report, decoded_bytes, unit, limit + 1)
                other_bytes = decoded_bytes if unit == "stored" else over.stat().st_size
                assert other_bytes < limit

                result = directory / "consumer.json"
                accepted, diagnostics = invoke([binary, *args, exact], root, result, 20)
                value = json.loads(result.read_bytes())
                if reader == "review":
                    assert len(value["candidates"]) == 1
                    assert value["candidates"][0]["execution"]["status"] == "survived"
                else:
                    assert len(value["inputs"]) == 2
                    assert all(row["usable"] for row in value["inputs"])
                    assert value["comparisons"][0]["common"] == 1
                    assert "identical bytes" not in diagnostics

                refused, diagnostics = invoke(
                    [binary, *args, over], root, result, 20, expected_exit=2
                )
                assert str(over) in diagnostics
                assert f"{unit} report byte limit exceeded" in diagnostics
                assert not result.stat().st_size and not store.exists()
                observations.append(
                    {
                        "reader": reader,
                        "unit": unit,
                        "file_limit_bytes": limit,
                        "exact": accepted,
                        "one_over": refused,
                    }
                )
        return observations


def measure_jsonl_byte_limits(binary):
    with tempfile.TemporaryDirectory(prefix="hoimin-report-jsonl-budget-") as scratch:
        directory = Path(scratch)
        root, plan, report, _ = generate(binary, directory, 4, 20)
        lines = (directory / "live.jsonl").read_bytes().splitlines()
        retained = [
            index
            for index, line in enumerate(lines)
            if json.loads(line)["kind"] != "diagnostic"
        ]
        progress = ["progress", report]
        store = directory / "reviews.sqlite3"
        review = ["review", "list", plan, "--store", store, "--report"]
        observations = []
        for limit in ("line", "retained"):
            archives = []
            for excess in (0, 1):
                sizes = [len(line) for line in lines]
                if limit == "line":
                    sizes[0] = JSONL_LINE_BYTES + excess
                    assert sum(sizes[index] for index in retained) < REVIEW_FILE_BYTES
                else:
                    allowance = PROGRESS_RETAINED_BYTES + excess
                    padding = allowance - sum(sizes[index] for index in retained)
                    per_line, remainder = divmod(padding, len(retained))
                    for ordinal, index in enumerate(retained):
                        sizes[index] += per_line + (ordinal < remainder)
                    assert max(sizes) < JSONL_LINE_BYTES
                    assert sum(sizes[index] for index in retained) == allowance
                plain = directory / "indented.jsonl"
                with plain.open("wb") as output:
                    for line, size in zip(lines, sizes, strict=True):
                        output.write(b" " * (size - len(line)))
                        output.write(line)
                        output.write(b"\n")
                assert plain.stat().st_size == sum(sizes) + len(lines)
                assert plain.stat().st_size < (
                    REVIEW_FILE_BYTES if limit == "line" else PROGRESS_FILE_BYTES
                )
                archive = directory / f"{limit}-{excess}.zst"
                invoke(["zstd", "-q", "-c", plain], root, archive, 20)
                archives.append(archive)

            for reader, args in (("progress", progress), ("review", review)):
                if reader == "review" and limit == "retained":
                    continue
                exact, over = archives
                result = directory / "consumer.json"
                accepted, _ = invoke([binary, *args, exact], root, result, 20)
                value = json.loads(result.read_bytes())
                if reader == "progress":
                    assert len(value["inputs"]) == 2
                    assert all(row["usable"] for row in value["inputs"])
                    assert value["comparisons"][0]["common"] == 4
                else:
                    assert len(value["candidates"]) == 4
                    assert all(
                        row["execution"]["status"] == "survived"
                        for row in value["candidates"]
                    )

                refused, diagnostics = invoke(
                    [binary, *args, over], root, result, 20, expected_exit=2
                )
                expected = (
                    "JSONL line byte limit exceeded"
                    if limit == "line"
                    else "retained report byte limit exceeded"
                )
                assert str(over) in diagnostics and expected in diagnostics
                assert not result.stat().st_size and not store.exists()
                observations.append(
                    {
                        "reader": reader,
                        "limit": limit,
                        "exact": accepted,
                        "one_over": refused,
                    }
                )
        return observations


def write_candidate_fixture(path, seed, candidates, count):
    started = seed["run_started"].copy()
    started.pop("verification_selection", None)
    baseline = seed["baseline_finished"]
    first_sequence = baseline["sequence"] + 1
    mutant_started = seed["mutant_started"]
    mutant_finished = seed["mutant_finished"]
    summary = seed["run_finished"].copy()
    summary.pop("verification_selection", None)
    summary["sequence"] = first_sequence + 2 * count
    summary["counts"] = dict(summary["counts"], survived=count)

    with path.open("w", encoding="utf-8", newline="\n") as output:

        def emit(event):
            output.write(json.dumps(event, separators=(",", ":")) + "\n")

        emit(started)
        emit(baseline)
        for index, ranked in enumerate(candidates[:count]):
            sequence = first_sequence + 2 * index
            candidate = {key: ranked[key] for key in mutant_finished["candidate"]}
            emit(
                dict(
                    mutant_started,
                    sequence=sequence,
                    mutant_id=candidate["id"],
                    mutant_sequence=candidate["sequence"],
                )
            )
            emit(dict(mutant_finished, sequence=sequence + 1, candidate=candidate))
        emit(summary)


def measure_candidate_limit(binary):
    with tempfile.TemporaryDirectory(prefix="hoimin-report-count-") as scratch:
        directory = Path(scratch)
        root, plan, _, _ = generate(
            binary, directory, CANDIDATE_LIMIT + 1, 60, selected=1
        )
        candidates = json.loads(plan.read_bytes())["candidates"]
        with (directory / "live.jsonl").open("rb") as live:
            seed = {event["kind"]: event for event in map(json.loads, live)}

        archives = []
        for count in (CANDIDATE_LIMIT, CANDIDATE_LIMIT + 1):
            plain = directory / "candidate-fixture.jsonl"
            write_candidate_fixture(plain, seed, candidates, count)
            decoded = plain.stat().st_size
            assert decoded < PROGRESS_RETAINED_BYTES
            archive = directory / f"candidates-{count}.zst"
            invoke(["zstd", "-q", "-c", plain], root, archive, 20)
            archives.append((archive, decoded))

        (exact, exact_decoded), (over, over_decoded) = archives
        result = directory / "progress.json"
        accepted, _ = invoke([binary, "progress", exact, exact], root, result, 45)
        comparison = json.loads(result.read_bytes())
        assert len(comparison["inputs"]) == 2
        assert all(row["usable"] for row in comparison["inputs"])
        assert [row["common"] for row in comparison["comparisons"]] == [CANDIDATE_LIMIT]

        refused, diagnostic = invoke(
            [binary, "progress", exact, over], root, result, 45, expected_exit=2
        )
        assert str(over) in diagnostic
        assert "report candidate identity limit exceeded" in diagnostic
        assert not result.stat().st_size

        store = directory / "reviews.sqlite3"
        _, diagnostic = invoke(
            [binary, "review", "list", plan, "--report", exact, "--store", store],
            root,
            result,
            45,
            expected_exit=2,
        )
        assert "decoded report byte limit exceeded" in diagnostic
        assert not result.stat().st_size and not store.exists()
        return {
            "candidate_limit": CANDIDATE_LIMIT,
            "exact": dict(accepted, decoded_bytes=exact_decoded),
            "one_over": dict(refused, decoded_bytes=over_decoded),
        }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument(
        "--aggregate",
        action="store_true",
        help="measure progress with 16 and 128 inputs",
    )
    mode.add_argument(
        "--required-byte-limits",
        action="store_true",
        help="check the 2 GiB stored and decoded progress budgets at exact fit and one byte over",
    )
    mode.add_argument(
        "--candidate-limit",
        action="store_true",
        help="check the progress candidate identity limit",
    )
    mode.add_argument(
        "--file-byte-limits",
        action="store_true",
        help="check progress and review per-file byte limits",
    )
    mode.add_argument(
        "--jsonl-byte-limits",
        action="store_true",
        help="check JSONL physical-line and retained-event byte limits",
    )
    args = parser.parse_args()
    if platform.system() != "Darwin":
        parser.error("this probe uses macOS wait4 resource measurements in bytes")
    binary = args.binary.resolve(strict=True)
    if (
        args.required_byte_limits
        or args.file_byte_limits
        or args.jsonl_byte_limits
        or args.candidate_limit
    ) and not shutil.which("zstd"):
        parser.error("the boundary probes need zstd on PATH")
    if args.required_byte_limits:
        observations = measure_required_byte_limits(binary)
    elif args.file_byte_limits:
        observations = measure_file_byte_limits(binary)
    elif args.jsonl_byte_limits:
        observations = measure_jsonl_byte_limits(binary)
    elif args.candidate_limit:
        observations = [measure_candidate_limit(binary)]
    elif args.aggregate:
        observations = [measure(binary, AGGREGATE_CANDIDATES, aggregate=True)]
    else:
        observations = [measure(binary, count) for count in SIZES]
    print(
        json.dumps(
            {
                "platform": platform.platform(),
                "binary_sha256": hashlib.sha256(binary.read_bytes()).hexdigest(),
                "observations": observations,
            },
            indent=2,
        )
    )


if __name__ == "__main__":
    main()
