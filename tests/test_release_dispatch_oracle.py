from __future__ import annotations

import json
import os
import shlex
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import TypedDict

import pytest
import yaml
from release_dispatch_fixture import Child, Server, accept, read_server
from test_release import command

ROOT = Path(__file__).resolve().parents[1]


class Action(TypedDict, total=False):
    action: str
    reply: str
    attempt: int
    accept: bool
    revision: int
    id: int
    tag_exists: bool
    branch_exists: bool
    remote_tracking: bool


TraceRow = TypedDict(
    "TraceRow",
    {"from": Action, "state": Server, "result": str | dict[str, str | int] | None},
)


class Fixture(TypedDict):
    schema: int
    mode: str
    id: str
    trace: list[TraceRow]


def dispatch_cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/release-dispatch.jsonl"
    cases = [json.loads(line) for line in corpus.read_text().splitlines()]
    return [pytest.param(case, id=case["id"]) for case in cases]


def git(repo: Path, *args: str) -> str:
    result = command("git", *args, cwd=repo)
    assert result.returncode == 0, result.stderr
    return result.stdout.strip()


def init_history(repo: Path) -> dict[int, str]:
    git(repo, "init", "--initial-branch=main", "-q")
    git(repo, "config", "user.name", "Dispatch fixture")
    git(repo, "config", "user.email", "dispatch-fixture@example.invalid")
    git(repo, "config", "commit.gpgsign", "false")
    git(repo, "commit", "--allow-empty", "-qm", "Release")
    original = git(repo, "rev-parse", "HEAD")
    git(repo, "tag", "v1.2.3")
    git(repo, "commit", "--allow-empty", "-qm", "Advanced main")
    advanced = git(repo, "rev-parse", "HEAD")
    tree = git(repo, "rev-parse", "HEAD^{tree}")
    divergent = git(repo, "commit-tree", tree, "-m", "Independent history")
    git(repo, "checkout", "--detach", original)
    git(repo, "update-ref", "refs/heads/main", original)
    return {1: original, 2: advanced, 3: divergent}


def install_local_commands(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    for tool in ("gh", "uv"):
        launcher = shlex.join(
            [sys.executable, str(ROOT / "tests/release_dispatch_fixture.py"), tool]
        )
        path = fake_bin / tool
        path.write_text(f'#!/bin/bash\nexec {launcher} "$@"\n')
        path.chmod(0o755)
    monkeypatch.setenv("PATH", str(fake_bin) + os.pathsep + os.environ["PATH"])
    monkeypatch.setenv("GIT_CONFIG_NOSYSTEM", "1")
    monkeypatch.setenv("GIT_CONFIG_GLOBAL", os.devnull)
    monkeypatch.setenv("GH_TOKEN", "local-fixture")
    monkeypatch.setenv("GH_REPO", "HayaoSuzuki/hoimin")
    monkeypatch.setenv("TAG", "v1.2.3")
    monkeypatch.setenv("MANUAL_TAG", "v1.2.3")


def preparation_result(
    repo: Path,
    output: Path,
    result: subprocess.CompletedProcess[str],
    child_id: int,
    revisions: dict[int, str],
) -> dict[str, str | int]:
    if result.returncode != 0:
        assert not output.exists()
        assert not (repo / "release-assets").exists()
        if "+ git merge-base --is-ancestor " in result.stderr:
            return {"kind": "not_reachable"}
        assert "+ git rev-parse 'v1.2.3^{commit}'" in result.stderr
        return {"kind": "unresolved_revision"}
    outputs = dict(line.split("=", 1) for line in output.read_text().splitlines())
    sha = outputs["commit"]
    assert outputs == {
        "tag": "v1.2.3",
        "commit": sha,
        "artifact": f"pypi-wheels-{child_id}-{sha}",
    }
    assert (repo / "dist").is_dir()
    revision = next(
        revision for revision, candidate in revisions.items() if sha == candidate
    )
    return {"kind": "admitted", "commit": revision}


def prepare_child(
    parent: Path,
    revisions: dict[int, str],
    child: Child,
    *,
    action: Action,
    script: str,
) -> dict[str, str | int]:
    workspace = parent.parent
    repo = Path(tempfile.mkdtemp(prefix="prepare-", dir=workspace))
    git(workspace, "clone", "-q", str(parent), str(repo))
    git(repo, "checkout", "--detach", revisions[child["checkout"]])
    if not action["tag_exists"]:
        git(repo, "tag", "-d", "v1.2.3")
    if action["branch_exists"]:
        git(repo, "branch", "v1.2.3", revisions[2])
    if action["remote_tracking"]:
        git(repo, "update-ref", "refs/remotes/origin/v1.2.3", revisions[2])
    output = repo / "outputs"
    with pytest.MonkeyPatch.context() as context:
        context.setenv("GITHUB_OUTPUT", str(output))
        context.setenv("GITHUB_RUN_ID", str(child["id"]))
        context.setenv(
            "EXPECTED_TAG_COMMIT", revisions[1 if action["tag_exists"] else 2]
        )
        result = command("bash", "-e", "-x", "-c", script, cwd=repo)
    return preparation_result(repo, output, result, child["id"], revisions)


@pytest.mark.skipif(
    os.name != "posix", reason="The workflow executes on Ubuntu with Bash"
)
@pytest.mark.parametrize("case", dispatch_cases())
def test_release_dispatch_and_captured_checkout_match_lean(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, case: Fixture
) -> None:
    assert case["schema"] == 1
    assert case["mode"] == "internal-fixture"
    install_local_commands(tmp_path, monkeypatch)
    parent = tmp_path / "repo"
    parent.mkdir()
    revisions = init_history(parent)
    jobs = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())["jobs"]
    producer = jobs["dispatch-pypi"]["steps"][0]
    assert producer["env"]["TAG"] == "${{ needs.prepare.outputs.tag }}"
    preparation = jobs["pypi-prepare"]
    checkout = next(
        step
        for step in preparation["steps"]
        if step.get("uses", "").startswith("actions/checkout@")
    )
    assert checkout["with"].get("ref", "${{ github.sha }}") == "${{ github.sha }}"
    assert checkout["with"]["fetch-depth"] == 0
    consumer = next(
        step for step in preparation["steps"] if step.get("id") == "prepare"
    )
    assert consumer["env"]["MANUAL_TAG"] == "${{ inputs.pypi_tag }}"
    assert preparation["outputs"]["production"] == "${{ inputs.pypi_production }}"
    path = parent / "server.json"
    server: Server = {"main": 1, "attempts": 0, "waiting": [], "runs": []}
    path.write_text(json.dumps(server))

    for row in case["trace"]:
        event = row["from"]
        observed: str | dict[str, str | int] | None = None
        match event["action"]:
            case "send":
                monkeypatch.setenv("DISPATCH_REPLY", event["reply"])
                result = command("bash", "-e", "-c", producer["run"], cwd=parent)
                observed = "acknowledged" if result.returncode == 0 else "failed"
                server = read_server(path)
            case "move":
                server["main"] = event["revision"]
                git(
                    parent,
                    "update-ref",
                    "refs/heads/main",
                    revisions[event["revision"]],
                )
            case "settle":
                attempt = event["attempt"]
                server["waiting"].remove(attempt)
                if event["accept"]:
                    accept(server, attempt)
            case "prepare":
                child = next(
                    child for child in server["runs"] if child["id"] == event["id"]
                )
                observed = prepare_child(
                    parent,
                    revisions,
                    child,
                    action=event,
                    script=consumer["run"],
                )
            case _:
                pytest.fail(f"unsupported action {event}")
        path.write_text(json.dumps(server))
        assert observed == row["result"]
        assert server == row["state"]
