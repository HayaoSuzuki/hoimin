"""Test command for the disposable database experiment. Never uses a default DB."""

import json
import os
import sqlite3
import subprocess
import sys
import time
from contextlib import closing
from pathlib import Path


def sql(container, database, query):
    if container:
        return subprocess.check_output(
            [
                "docker",
                "exec",
                container,
                "psql",
                "-XAtq",
                "-v",
                "ON_ERROR_STOP=1",
                "-U",
                "postgres",
                "-d",
                database,
                "-c",
                query,
            ],
            text=True,
            timeout=10,
        ).strip()
    with closing(sqlite3.connect(database.as_uri() + "?mode=rw", uri=True)) as conn:
        result = conn.execute(query).fetchone()
        conn.commit()
        return str(result[0]) if result else ""


def wait_for(path):
    deadline = time.monotonic() + 10
    while not path.exists():
        if time.monotonic() > deadline:
            raise TimeoutError(path)
        time.sleep(0.01)


def main(directory):
    from calc import pair

    config = json.loads((directory / "inputs.json").read_text())
    case = config["case"]
    root = Path(os.environ["HOIMIN_WORKER_ROOT"])
    mutant = os.environ.get("HOIMIN_MUTANT_ID")
    owner = config["ids"].index(mutant) + 1
    container = config["container"]
    if config.get("managed"):
        from hooks import record

        name = record(directory, "test")
    else:
        name = config["names"][owner - 1]
    database = (
        name if container else (directory if name else root) / (name or "seed.db")
    )

    def execute(query):
        return sql(container, database, query)

    # Force write A, write B, read A on both isolated and shared databases.
    # Each operation commits before the next barrier. No lock error is a verdict.
    parallel = config["jobs"] == 2
    if parallel and owner == 3:
        wait_for(directory / "first")
    if case == "shared":
        execute("UPDATE fixture SET writer = 0")
    before = int(execute("SELECT writer FROM fixture"))
    setup_error = case == "setup" and owner == 2
    if not setup_error:
        execute(f"UPDATE fixture SET writer = {owner}")
    if parallel and owner == 2:
        (directory / "first").touch()
        wait_for(directory / "second")
    if parallel and owner == 3:
        (directory / "second").touch()
    after = int(execute("SELECT writer FROM fixture"))
    code = (
        75
        if setup_error or (case == "baselineFailure" and owner == 1)
        else int(before != 0 or after != owner or pair(1, 0) != (1, 1))
    )
    with (directory / f"{owner}.json").open("x") as receipt:
        json.dump(
            {
                "root": str(root),
                "run": os.environ["HOIMIN_RUN_ID"],
                "mutant": mutant,
                "before": before,
                "after": after,
                "code": code,
            },
            receipt,
        )
    if (case == "timeout" and owner == 2) or (case == "baselineTimeout" and owner == 1):
        time.sleep(60)  # committed, no teardown
    return code


if __name__ == "__main__":
    sys.exit(main(Path(sys.argv[1])))
