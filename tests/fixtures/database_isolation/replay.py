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
        *(["--baseline-timeout", "2s"] if case == "baselineTimeout" else []),
        "--mutant-timeout",
        "2s" if case == "timeout" else "30s",
        "--total-timeout",
        "90s",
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
    require([c["line"] for c in candidates] == [2, 3], candidates)
    ids = [None, *(c["id"] for c in candidates)]
    require(len(set(ids)) == 3, ids)
    return root, manifest, ids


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
    (baseline,) = [e for e in events if e["kind"] == "baseline_finished"]
    require(baseline["termination"] == {"Exit": 0}, baseline)
    require(all(e["run_id"] == baseline["run_id"] for e in events), "mixed runs")
    finished = [e for e in events if e["kind"] == "mutant_finished"]
    mutants = {e["candidate"]["id"]: e for e in finished}
    require(len(finished) == 2 and set(mutants) == set(ids[1:]), finished)
    observed, roots = [], []
    for owner, mutant in enumerate(ids, 1):
        record = json.loads((directory / f"{owner}.json").read_text())
        require(
            record["run"] == baseline["run_id"] and record["mutant"] == mutant, record
        )
        roots.append(record["root"])
        status = "passed"
        if mutant:
            event = mutants[mutant]
            status = event["status"]
            if status != "timeout":
                require(
                    event["outcome"]["executed"]["termination"]
                    == {"Exit": record["code"]},
                    event,
                )
        observed.append(
            {"before": record["before"], "after": record["after"], "status": status}
        )
    require(len(set(roots)) == jobs and (jobs == 1 or roots[1] != roots[2]), roots)
    require(observed == schedule["observations"], (case, observed, schedule))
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
        require(schedule["mode"] == "strict" and schedule["schema"] == 1, schedule)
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
