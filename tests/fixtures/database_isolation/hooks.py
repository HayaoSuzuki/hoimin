"""Exercise real project hooks with one disposable database per handle."""

import json
import os
import re
import sqlite3
import subprocess
import sys
import time
from pathlib import Path

from probe import sql


def record(directory, phase):
    name = os.environ["HOIMIN_ENVIRONMENT_ID"]
    if not re.fullmatch("h[0-9a-f]{32}", name):
        raise ValueError(name)
    worker = Path(os.environ["HOIMIN_WORKER_ROOT"]).resolve()
    project = directory / "project"
    cwd = {project: "project", worker: "worker"}.get(Path.cwd(), "other")
    view = [
        phase,
        cwd,
        "project" if worker == project else "worker",
        "mutant" if "HOIMIN_MUTANT_ID" in os.environ else "none",
    ]
    with (directory / f"{name}.calls").open("a") as log:
        entry = [
            view,
            os.environ["HOIMIN_RUN_ID"],
            str(worker),
            os.getenv("HOIMIN_MUTANT_ID"),
        ]
        print(json.dumps(entry), file=log)
    return name


def main(directory, phase):
    name = record(directory, phase)
    config = json.loads((directory / "inputs.json").read_text())
    case, container = config["case"], config["container"]
    database = name if container else directory / name
    seed = int(Path("seed.txt").read_text()) if phase != "destroy" else None
    if phase == "create":
        if container:
            sql(container, "postgres", f"CREATE DATABASE {name}")
        else:
            sqlite3.connect(database).close()
        sql(container, database, "CREATE TABLE fixture(writer INTEGER NOT NULL)")
        sql(container, database, f"INSERT INTO fixture VALUES ({seed})")
    elif phase == "reset":
        if case in ("hookTimeout", "cancel"):
            (directory / "resetting").touch()
            time.sleep(60)
        sql(container, database, f"UPDATE fixture SET writer = {seed}")
    elif phase == "destroy":
        if container:
            sql(container, "postgres", f"DROP DATABASE {name}")
        else:
            database.unlink()
        (directory / f"{name}.removed").touch()
        if config.get("disposal"):
            ids = sorted(log.stem for log in directory.glob("*.calls"))
            action = config["disposal"][ids.index(name)]
            if config["portable_pipes"]:
                # Keep the inherited descriptors open beyond the one-second
                # output grace. This child does no work and exits on its own.
                subprocess.Popen(
                    [sys.executable, "-c", "import time; time.sleep(2.5)"],
                    start_new_session=True,
                )
            if action == "timeout":
                time.sleep(60)
            sys.exit(int(action.removeprefix("exit:")))
    if phase == case:
        print("private hook output")
        sys.exit(75)


if __name__ == "__main__":
    main(Path(sys.argv[1]), sys.argv[2])
