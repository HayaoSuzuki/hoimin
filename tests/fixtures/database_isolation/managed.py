"""Replay the Lean environment protocol against actual CLI commands."""

import argparse
import json
import os
import signal
import subprocess
import sys
import tempfile
from collections import Counter
from pathlib import Path
from typing import Any

from probe import wait_for
from replay import CORPUS, invocation, plan, postgres, require


def replay(binary, schedule, directory, container, disposal=None):
    case, jobs = schedule["id"], len(schedule["calls"])
    timeout = "2s" if case == "hookTimeout" else "30s"
    if disposal:
        timeout = "3s"
    hooks = f'[tool.hoimin.environments.database]\ninputs = ["hooks.py", "seed.txt"]\ntimeout = "{timeout}"\n'
    for phase in ["create", "reset", "destroy"]:
        argv = [sys.executable, "-B", "hooks.py", str(directory), phase]
        hooks += f"{phase} = {json.dumps(argv)}\n"
    root, manifest, ids = plan(binary, directory, case, jobs, hooks)
    config = {
        "case": case,
        "jobs": jobs,
        "ids": ids,
        "container": container,
        "managed": True,
        "disposal": disposal["hooks"] if disposal else None,
        "portable_pipes": bool(disposal and disposal.get("portablePipes")),
    }
    (directory / "inputs.json").write_text(json.dumps(config))
    command = [binary, "verify", manifest, "--candidate", ids[1], "--candidate", ids[2]]
    if case == "parallel":
        command = invocation(binary, "run", root, directory, case, jobs, managed=True)
    if case == "serial":
        for filename in ("pyproject.toml", "hooks.py", "seed.txt"):
            file = root / filename
            original = file.read_bytes()
            file.write_bytes(original + b"# drift")
            changed = subprocess.run(
                command, capture_output=True, timeout=30, check=False
            )
            require(
                changed.returncode != 0 and b"fingerprint" in changed.stderr, changed
            )
            file.write_bytes(original)
        plain = invocation(binary, "run", root, directory, case, jobs)
        plain = plain[: plain.index("--")] + [
            "--fingerprint-file",
            "pyproject.toml",
            "--",
            sys.executable,
            "-c",
            "import os; assert 'HOIMIN_ENVIRONMENT_ID' not in os.environ",
        ]
        unknown = subprocess.run(
            [*plain[:2], "--environment", "missing", *plain[2:]],
            capture_output=True,
            timeout=30,
            check=False,
        )
        require(
            unknown.returncode != 0 and b"environment.config" in unknown.stderr, unknown
        )
        for text in (hooks, "[broken"):
            (root / "pyproject.toml").write_text(text)
            unmanaged = subprocess.run(
                plain, capture_output=True, timeout=30, check=False
            )
            require(unmanaged.returncode == 0, unmanaged)
        (root / "pyproject.toml").write_text(hooks)
    require(not list(directory.glob("*.calls")), "unexpected provisioning")
    env = dict(
        os.environ, HOIMIN_ENVIRONMENT_ID="inherited", HOIMIN_MUTANT_ID="inherited"
    )
    with (
        tempfile.TemporaryFile() as out,
        tempfile.TemporaryFile() as err,
        subprocess.Popen(command, stdout=out, stderr=err, env=env) as process,
    ):
        try:
            if case == "cancel":
                wait_for(directory / "resetting")
                process.send_signal(signal.SIGINT)
            process.wait(timeout=95)
            out.seek(0)
            err.seek(0)
            stdout, stderr = out.read(), err.read()
        finally:
            if process.poll() is None:
                process.kill()
    require(b"private hook output" not in stdout + stderr, "leaked hook output")
    events = [json.loads(line) for line in stdout.splitlines()]
    require(
        process.returncode == schedule["exit"] and events,
        (case, process.returncode, stdout, stderr),
    )
    summary = events[-1]
    require(
        summary["kind"] == "run_finished"
        and summary["exit_code"] == process.returncode
        and summary["complete"] == (process.returncode == 0),
        (summary, stderr),
    )
    calls, by_root, tests = [], {}, []
    for log in directory.glob("*.calls"):
        rows = [json.loads(line) for line in log.read_text().splitlines()]
        require({r[1] for r in rows} == {summary["run_id"]}, rows)
        require(len({r[2] for r in rows}) == 1, rows)
        by_root[rows[0][2]] = log.stem
        calls.append([r[0] for r in rows])
        tests.extend((root, mid) for view, _, root, mid in rows if view[0] == "test")
        require(log.with_suffix(".removed").exists(), log)
    require(
        len(by_root) == jobs and sorted(calls) == sorted(schedule["calls"]),
        (case, calls, stderr),
    )
    finished = [e for e in events if e["kind"] == "mutant_finished"]
    if case in ("baselineFailure", "baselineTimeout"):
        (baseline,) = [e for e in events if e["kind"] == "baseline_finished"]
        termination = "Timeout" if case == "baselineTimeout" else {"Exit": 75}
        require(baseline["termination"] == termination, (case, events))
        require(not any(e["kind"] == "mutant_started" for e in events), events)
    results = {e["candidate"]["id"]: e["status"] for e in finished}
    expected = schedule["results"]
    for event in finished:
        if event["status"] == "not_run":
            require(event["outcome"] == "not_run", event)
    require(
        len(finished) == len(expected)
        and results == dict(zip(ids[1 : 1 + len(expected)], expected, strict=True)),
        (case, results, events),
    )
    baseline = check_receipts(
        directory, schedule["receipts"], ids, summary["run_id"], tests
    )
    if disposal:
        if disposal.get("portablePipes"):
            check_cleanup(summary, set(by_root), disposal, stderr)
        require(baseline in by_root and jobs == 2, (baseline, by_root))
        return check_display(
            sorted(by_root.values()), by_root[baseline], disposal, stderr
        )
    if process.returncode == 2:
        phase = "reset" if case == "hookTimeout" else case
        require(
            any(
                e.get("code") == f"environment.{phase}" and e.get("level") == "error"
                for e in map(json.loads, stderr.splitlines())
            ),
            (stderr, events),
        )
    print(case, calls, list(results.values()), process.returncode, flush=True)


def check_receipts(directory, expected, ids, run_id, tests):
    # Discover files independently of both the hook log and Lean's rows.
    files = {p.name for p in directory.glob("*.json") if p.stem.isdecimal()}
    names = {f"{row['writer']}.json" for row in expected}
    require(
        files == names and len(names) == len(expected) == len(tests),
        ("receipt coverage", names, files, tests),
    )
    baseline, observed = None, []
    for row in expected:
        owner = row["writer"]
        receipt = json.loads((directory / f"{owner}.json").read_text())
        require(
            receipt["run"] == run_id
            and receipt["mutant"] == ids[owner - 1]
            and receipt["before"] == row["before"]
            and receipt["after"] == row["after"],
            ("database receipt", row, receipt),
        )
        root = str(Path(receipt["root"]).resolve())
        if receipt["mutant"] is None:
            baseline = root
        observed.append((root, receipt["mutant"]))
    require(Counter(observed) == Counter(tests), ("worker receipts", tests, observed))
    return baseline


def check_cleanup(
    summary: dict[str, Any], roots: set[str], disposal: dict[str, Any], stderr: bytes
) -> None:
    # A pipe timeout does not reveal whether the output collector joined.
    # Compare the summary with the actual directories before checking stderr.
    (execution,) = [
        row for row in summary["disk"]["cleanup"] if row["root_id"] == "execution"
    ]
    status = execution["status"]
    require(status in ("deferred", "clean"), execution)
    paths = [Path(root) for root in roots]
    require(len(paths) == len(disposal["results"]), paths)
    remaining = execution["remaining_root"]
    if status == "deferred":
        require(remaining and execution["removed_entries"] == 0, execution)
        require(
            all(p.is_dir() and p.is_relative_to(remaining) for p in paths),
            (execution, paths),
        )
    else:
        require(remaining is None and execution["removed_entries"] > 0, execution)
        require(not any(p.exists() for p in paths), (execution, paths))

    count = disposal["deferrals"][status]
    diagnostics = list(map(json.loads, stderr.splitlines()))
    deferred = [e for e in diagnostics if e["code"] == "workspace.cleanup.deferred"]
    failures = [e for e in diagnostics if e["code"] == "run.finalization.failed"]
    require(len(deferred) == len(failures) == count, (execution, stderr))
    require(all(e["level"] == "error" for e in deferred + failures), stderr)
    if count:
        require(
            failures[0]["message"]
            == f"workspace.cleanup.deferred: {deferred[0]['message']}",
            stderr,
        )


def check_display(ids, baseline, disposal, stderr):
    # hooks.py assigns outcomes by sorted name. The baseline ran on worker
    # zero, so its receipt selects the order independently of the message.
    templates = {
        "unconfirmed:exit:75:false": "environment.destroy: {} unconfirmed (Exit(75), output CloseTimedOut)",
        "failed:75": "environment.destroy for {}: Exit(75), output Complete",
        "unconfirmed:timeout:true": "environment.destroy: {} unconfirmed (Timeout, output Complete)",
    }
    order = disposal["orderByBaseline"][ids.index(baseline)]
    rows = [templates[disposal["results"][i]].format(ids[i]) for i in order]
    expected = [("error", ", ".join(rows))] if rows else []
    diagnostics = list(map(json.loads, stderr.splitlines()))
    if disposal.get("portablePipes"):
        for event in diagnostics:
            if event["code"] == "run.finalization.failed":
                require(all(name not in event["message"] for name in ids), stderr)
                require(
                    event["message"].count("workspace.cleanup.deferred") == 1, stderr
                )
    actual = [
        (event["level"], event["message"])
        for event in diagnostics
        if event.get("code") == "environment.destroy"
    ]
    if actual == expected:
        return None
    return {
        "hooks": disposal["hooks"],
        "ids": ids,
        "baseline": baseline,
        "expected": expected,
        "actual": actual,
        "codes": [event.get("code") for event in diagnostics],
    }


def replay_disposals(binary, parallel, container):
    rows = CORPUS.with_name("environment-disposal.jsonl").read_text().splitlines()
    cases = [row for row in map(json.loads, rows) if row["mode"] == "strict"]
    require(len(cases) == 10, cases)
    if sys.platform != "darwin":
        # Only macOS guarantees the portable backend in this CLI fixture.
        cases = [case for case in cases if not case.get("portablePipes")]
    if container:
        cases = [case for case in cases if case["hooks"] == ["exit:75", "timeout"]]
        require(len(cases) == 1, cases)
    mismatches = []
    for case in cases:
        require(case["schema"] == 2, case)
        schedule = {**parallel, "exit": case["exit"]}
        with tempfile.TemporaryDirectory() as tmp:
            mismatch = replay(binary, schedule, Path(tmp).resolve(), container, case)
            if mismatch is not None:
                mismatches.append(mismatch)
    require(not mismatches, ("disposal diagnostics", mismatches))
    print("Matched paired disposal diagnostics", len(cases), flush=True)


def run(binary, container=None):
    corpus = CORPUS.with_name("managed-environment.jsonl")
    lines = corpus.read_text().splitlines()
    require(len(lines) == 10, "unexpected corpus size")
    schedules = list(map(json.loads, lines))
    for schedule in schedules:
        require(schedule["mode"] == "strict" and schedule["schema"] == 2, schedule)
        if os.name == "nt" and schedule["id"] == "cancel":
            continue
        if container and schedule["id"] not in ("serial", "parallel", "reset"):
            continue
        with tempfile.TemporaryDirectory() as tmp:
            replay(binary, schedule, Path(tmp).resolve(), container)
    parallel = next(s for s in schedules if s["id"] == "parallel")
    replay_disposals(binary, parallel, container)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--postgres", action="store_true")
    args = parser.parse_args()
    binary = args.binary.resolve()
    run(binary)
    if args.postgres:
        postgres(binary, run)
