"""Replay the Lean schedules against a built hoimin and disposable databases."""

import argparse
import json
import os
import secrets
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from probe import sql

HERE = Path(__file__).resolve().parent
CORPUS = HERE.parents[2] / "formal/HoiminOracle/corpus/database-isolation.jsonl"


def require(ok, detail):
    if not ok:
        raise RuntimeError(detail)


def provision(root, case, container):
    seed = root / "seed.db"
    if container:
        template = "seed_" + case
        sql(container, "postgres", f"CREATE DATABASE {template}")
        seed = template
    else:
        sqlite3.connect(seed).close()
    sql(container, seed, "CREATE TABLE fixture(writer INTEGER NOT NULL)")
    sql(container, seed, "INSERT INTO fixture VALUES (0)")
    if case in ("shared", "residue"):
        names = [case] * 3
    elif container or case == "external":
        names = [f"db_{case}_{i}" for i in range(3)]
    else:
        names = [None] * 3
    for name in set(names):
        if container:
            sql(container, "postgres", f"CREATE DATABASE {name} TEMPLATE {seed}")
            database = name
        elif name is not None:
            database = shutil.copyfile(seed, root.parent / name)
        else:
            database = seed
        require(sql(container, database, "SELECT writer FROM fixture") == "0", name)
    return names


def invocation(binary, action, root, directory, case, jobs, *, managed=False):
    return [
        binary,
        action,
        "--root",
        root,
        "--file",
        "calc.py",
        "--operators",
        "binary_add_sub",
        "--jobs",
        str(jobs),
        "--allow-best-effort-memory",
        *(["--baseline-timeout", "2000"] if case == "baselineTimeout" else []),
        "--mutant-timeout",
        "2000" if case == "timeout" else "30000",
        "--total-timeout",
        "90000",
        *(["--environment", "database"] if managed else []),
        "--",
        sys.executable,
        "-B",
        "probe.py",
        directory,
    ]


def plan(binary, directory, case, jobs, hooks=None):
    root = directory / "project"
    root.mkdir()
    shutil.copyfile(HERE / "calc.py", root / "calc.py")
    shutil.copyfile(HERE / "probe.py", root / "probe.py")
    if hooks:
        (root / "pyproject.toml").write_text(hooks)
        (root / "seed.txt").write_text("0")
        shutil.copyfile(HERE / "hooks.py", root / "hooks.py")
    plan = subprocess.check_output(
        invocation(binary, "plan", root, directory, case, jobs, managed=bool(hooks)),
        timeout=60,
    )
    manifest = directory / "plan.json"
    manifest.write_bytes(plan)
    candidates = sorted(json.loads(plan)["candidates"], key=lambda c: c["line"])
    require(
        [(c["line"], c["sequence"]) for c in candidates] == [(2, 1), (3, 2)], candidates
    )
    ids = [None, *(c["id"] for c in candidates)]
    require(len(set(ids)) == 3, ids)
    return root, manifest, ids


def receipt_names(directory):
    return {p.name for p in directory.glob("*.json") if p.stem.isdecimal()}


def check_counts(actual, expected):
    # All scores in these two-candidate fixtures have denominator 1 or 2.
    # Compare the exact ratio and distinguish an absent score from zero.
    counts = dict(actual)
    score = counts.pop("score")
    if score is not None:
        require(type(score) in (int, float), ("score", score))
        numerator, denominator = score.as_integer_ratio()
        score = {"numerator": numerator, "denominator": denominator}
    require(
        all(type(n) is int for n in counts.values())
        and {**counts, "score": score} == expected,
        ("run counts", actual, expected),
    )


def check_report(events, ids, schedule, statuses, codes):
    # Diagnostics on stderr can leave gaps in the stdout sequence.
    run_id = events[-1]["run_id"]
    require(
        events[0]["kind"] == "run_started"
        and events[-1]["kind"] == "run_finished"
        and not any(e["kind"] in ("run_started", "run_finished") for e in events[1:-1])
        and all(e["run_id"] == run_id for e in events)
        and all(a["sequence"] < b["sequence"] for a, b in zip(events, events[1:])),
        ("run identity or sequence", events),
    )
    check_counts(events[-1]["counts"], schedule["counts"])
    baseline = [e for e in events if e["kind"] == "baseline_finished"]
    require(len(baseline) == int(bool(codes)), ("baseline count", baseline, codes))
    if codes:
        result = (
            "Timeout" if schedule["id"] == "baselineTimeout" else {"Exit": codes[0]}
        )
        require(baseline[0]["termination"] == result, ("baseline", baseline, result))
    # A parallel probe waits for the peer. Both announcements must
    # precede either return. A serial worker can run only one at a time.
    notices = []
    for event in events:
        if event["kind"] == "mutant_started":
            notices.append([event["kind"], event["mutant_sequence"]])
        elif event["kind"] == "mutant_finished":
            notices.append([event["kind"], event["candidate"]["sequence"]])
    require(notices in schedule["candidateEvents"], ("candidate order", notices))
    # Parallel workers may announce their candidates in either order.
    started = sorted(
        (e for e in events if e["kind"] == "mutant_started"),
        key=lambda e: e["mutant_sequence"],
    )
    finished = [e for e in events if e["kind"] == "mutant_finished"]
    selected = ids[1 : 1 + len(statuses)]
    require(
        len(finished) == len(statuses)
        and [e["mutant_id"] for e in started] == selected
        and {e["candidate"]["id"] for e in finished} == set(selected),
        ("candidate coverage", started, finished, selected),
    )
    by_id = {e["candidate"]["id"]: e for e in finished}
    for i, (start, status) in enumerate(zip(started, statuses, strict=True), 1):
        event = by_id[start["mutant_id"]]
        require(
            baseline
            and baseline[0]["sequence"] < start["sequence"] < event["sequence"]
            and start["mutant_sequence"] == event["candidate"]["sequence"] == i
            and event["status"] == status,
            ("candidate result", start, event, status),
        )
        if status == "not_run":
            require(event["outcome"] == "not_run", event)
        else:
            termination = "Timeout" if status == "timeout" else {"Exit": codes[i]}
            require(
                event["outcome"]["executed"]["termination"] == termination
                and event["outcome"]["executed"]["output_state"] == "complete",
                ("termination", event, termination),
            )
    return {candidate: event["status"] for candidate, event in by_id.items()}


def replay(binary, schedule, directory, container):
    case, jobs = schedule["id"], schedule["jobs"]
    start = time.monotonic()
    root, manifest, ids = plan(binary, directory, case, jobs)
    prepared = time.monotonic()
    names = provision(root, case, container)
    config = {
        "case": case,
        "jobs": jobs,
        "names": names,
        "container": container,
        "ids": ids,
    }
    (directory / "inputs.json").write_text(json.dumps(config))
    ready = time.monotonic()
    result = subprocess.run(
        [binary, "verify", manifest, "--candidate", ids[1], "--candidate", ids[2]],
        stdout=subprocess.PIPE,
        check=False,
        timeout=110,
    )
    end = time.monotonic()
    require(
        result.returncode == schedule["exit"], (case, result.returncode, result.stdout)
    )
    events = [json.loads(line) for line in result.stdout.splitlines()]
    summary = events[-1]
    require(
        summary["kind"] == "run_finished"
        and summary["exit_code"] == result.returncode
        and summary["complete"] == (result.returncode == 0),
        summary,
    )
    expected = schedule["observations"]
    results = check_report(
        events,
        ids,
        schedule,
        [row["status"] for row in expected[1:]],
        [row["code"] for row in expected],
    )
    names = receipt_names(directory)
    require(
        names == {f"{i}.json" for i in range(1, len(ids) + 1)},
        ("receipt coverage", names),
    )
    observed, roots = [], []
    for owner, mutant in enumerate(ids, 1):
        record = json.loads((directory / f"{owner}.json").read_text())
        require(
            record["run"] == summary["run_id"] and record["mutant"] == mutant, record
        )
        roots.append(record["root"])
        row = {k: record[k] for k in ("before", "after", "code")}
        require(
            row == {k: expected[owner - 1][k] for k in row}, (case, record, expected)
        )
        observed.append({**row, "status": results[mutant] if mutant else "passed"})
    require(len(set(roots)) == jobs and (jobs == 1 or roots[1] != roots[2]), roots)
    print(
        case,
        observed,
        f"plan={prepared - start:.3f}s setup={ready - prepared:.3f}s verify={end - ready:.3f}s",
    )
    return ids


def run(binary, container=None):
    ids = None
    for line in CORPUS.read_text().splitlines():
        schedule = json.loads(line)
        require(schedule["mode"] == "strict" and schedule["schema"] == 2, schedule)
        if container and schedule["id"] not in (
            "serial",
            "external",
            "shared",
            "residue",
        ):
            continue
        with tempfile.TemporaryDirectory() as tmp:
            current = replay(binary, schedule, Path(tmp).resolve(), container)
            require(ids is None or current == ids, current)
            ids = current
    if ids is None:
        raise RuntimeError("empty corpus")
    print("Matched", *ids[1:])
    return ids


def postgres(binary, exercise=run):
    project = "hoimin_probe_" + secrets.token_hex(8)
    print("Disposable project", project, flush=True)
    command = ["docker", "compose", "-f", HERE / "compose.yaml", "-p", project]
    env = dict(os.environ, PROBE_DB_PASSWORD=secrets.token_hex(24))
    try:
        subprocess.run(
            [*command, "up", "--wait", "--wait-timeout", "45"],
            env=env,
            check=True,
            timeout=180,
        )
        container = subprocess.check_output(
            [*command, "ps", "-q", "db"], env=env, text=True, timeout=15
        ).strip()
        require(container and len(container.splitlines()) == 1, "missing database")
        print("PostgreSQL", sql(container, "postgres", "SHOW server_version"))
        return exercise(binary, container)
    finally:
        # This file only declares disposable resources owned by this project.
        subprocess.run([*command, "down", "--volumes"], env=env, check=True, timeout=60)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument(
        "--postgres", action="store_true", help="also use a disposable Compose project"
    )
    args = parser.parse_args()
    binary = args.binary.resolve()
    sqlite_ids = run(binary)
    if args.postgres:
        require(postgres(binary) == sqlite_ids, "candidate IDs changed across backends")
