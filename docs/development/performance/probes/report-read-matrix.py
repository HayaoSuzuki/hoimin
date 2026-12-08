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
SAMPLES = 5


def invoke(argv, root, stdout, timeout):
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
    if process.returncode:
        raise RuntimeError(f"{argv} exited {process.returncode}: {diagnostics}")
    return (
        {
            "wall_ms": elapsed_ms,
            "cpu_ms": (usage.ru_utime + usage.ru_stime) * 1000,
            "peak_rss_bytes": usage.ru_maxrss,
        },
        diagnostics,
    )


def generate(binary, directory, count):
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
            "120s",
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
        [binary, "verify", plan, "--top", str(count), "--report-out", report],
        root,
        live,
        150,
    )
    with live.open("rb") as events:
        summary = json.loads(
            next(line for line in events if b'"kind":"run_finished"' in line)
        )
    assert summary["complete"] and summary["counts"]["survived"] == count
    return root, plan, report, live.stat().st_size


def measure(binary, count):
    with tempfile.TemporaryDirectory(prefix="hoimin-report-read-") as scratch:
        directory = Path(scratch)
        root, plan, report, decoded_bytes = generate(binary, directory, count)
        reports = [report]
        for index in range(1, 4):
            copy = directory / f"copy-{index}.zst"
            shutil.copyfile(report, copy)
            reports.append(copy)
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
                    inputs = 2 if mode == "progress_two" else 4
                    assert len(value["inputs"]) == inputs
                    assert all(row["usable"] for row in value["inputs"])
                    assert [pair["common"] for pair in value["comparisons"]] == [
                        count
                    ] * (inputs - 1)
                    assert stderr.count("identical bytes") == inputs - 1
                if sample:
                    measurements[mode].append(usage)
        return {
            "candidates": count,
            "stored_bytes": report.stat().st_size,
            "decoded_bytes": decoded_bytes,
            "samples": measurements,
        }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    args = parser.parse_args()
    if platform.system() != "Darwin":
        parser.error("this probe uses macOS wait4 resource measurements in bytes")
    binary = args.binary.resolve(strict=True)
    print(
        json.dumps(
            {
                "platform": platform.platform(),
                "binary_sha256": hashlib.sha256(binary.read_bytes()).hexdigest(),
                "observations": [measure(binary, count) for count in SIZES],
            },
            indent=2,
        )
    )


if __name__ == "__main__":
    main()
