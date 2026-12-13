from __future__ import annotations

import json
import os
import re
import shlex
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import NamedTuple, TypedDict
from unittest.mock import patch

import pytest
import yaml
from pytest_mock import MockerFixture
from release_dispatch_fixture import MANIFEST_DIGESTS, Server, accept, read_server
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
    tag_revision: int
    expected_commit: int | None


class PreparationRun(NamedTuple):
    id: int
    checkout: int
    expected_commit: int | None
    expected_manifest_sha256: str = ""


TraceRow = TypedDict(
    "TraceRow",
    {"from": Action, "state": Server, "result": str | dict[str, str | int] | None},
)


class Fixture(TypedDict):
    schema: int
    mode: str
    id: str
    trace: list[TraceRow]


class WorkflowExpected(TypedDict):
    append_attempted: bool
    appended: str
    success: bool
    upload_allowed: bool


class WorkflowFixture(TypedDict):
    id: str
    open_ok: bool
    remaining: int | None
    platform: str | None
    run_attempt: int
    expected: WorkflowExpected


def dispatch_cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/release-dispatch.jsonl"
    cases = [json.loads(line) for line in corpus.read_text().splitlines()]
    return [pytest.param(case, id=case["id"]) for case in cases]


def workflow_cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/build-attestation-staging.jsonl"
    rows = (
        json.loads(line) for line in corpus.read_text(encoding="utf-8").splitlines()
    )
    return [
        pytest.param(
            row["expected"]["result"],
            case,
            id=case["id"],
            marks=pytest.mark.skipif(
                case["platform"] is not None and case["platform"] != sys.platform,
                reason="The first append at the file-size limit is platform-specific",
            ),
        )
        for row in rows
        for case in row.get("workflow", [])
    ]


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


def install_local_commands(tmp_path: Path, mocker: MockerFixture) -> None:
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    for tool in ("gh", "uv"):
        launcher = shlex.join(
            [sys.executable, str(ROOT / "tests/release_dispatch_fixture.py"), tool]
        )
        path = fake_bin / tool
        path.write_text(f'#!/bin/bash\nexec {launcher} "$@"\n')
        path.chmod(0o755)
    mocker.patch.dict(
        os.environ,
        {
            "PATH": str(fake_bin) + os.pathsep + os.environ["PATH"],
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GH_TOKEN": "local-fixture",
            "GH_REPO": "HayaoSuzuki/hoimin",
            "TAG": "v1.2.3",
            "MANUAL_TAG": "v1.2.3",
            "EXPECTED_COMMIT": "",
            "EXPECTED_MANIFEST_SHA256": "",
            "MANIFEST_SHA256": MANIFEST_DIGESTS[1],
        },
    )


def preparation_result(
    repo: Path,
    output: Path,
    result: subprocess.CompletedProcess[str],
    child_id: int,
    revisions: dict[int, str],
) -> dict[str, str | int]:
    if result.returncode != 0:
        assert not output.exists()
        assert not (repo / "dist").exists()
        if "PyPI tag does not match the requested release commit." in result.stderr:
            return {"kind": "commit_mismatch"}
        if "+ git merge-base --is-ancestor " in result.stderr:
            return {"kind": "not_reachable"}
        assert "+ git rev-parse " in result.stderr
        return {"kind": "unresolved_revision"}
    outputs = dict(line.split("=", 1) for line in output.read_text().splitlines())
    sha = outputs["commit"]
    assert outputs == {
        "tag": "v1.2.3",
        "commit": sha,
        "artifact": f"pypi-wheels-{child_id}-1-{sha}",
    }
    assert (repo / "dist").is_dir()
    revision = next(
        revision for revision, candidate in revisions.items() if sha == candidate
    )
    return {"kind": "admitted", "commit": revision}


def prepare_child(
    parent: Path,
    revisions: dict[int, str],
    child: PreparationRun,
    *,
    action: Action,
    script: str,
) -> dict[str, str | int]:
    workspace = parent.parent
    repo = Path(tempfile.mkdtemp(prefix="prepare-", dir=workspace))
    git(workspace, "clone", "-q", str(parent), str(repo))
    git(repo, "checkout", "--detach", revisions[child.checkout])
    tag_revision = action["tag_revision"]
    if action.get("tag_exists", True):
        git(repo, "update-ref", "refs/tags/v1.2.3", revisions[tag_revision])
    else:
        git(repo, "tag", "-d", "v1.2.3")
    if action.get("branch_exists", False):
        git(repo, "branch", "v1.2.3", revisions[2])
    if action.get("remote_tracking", False):
        git(repo, "update-ref", "refs/remotes/origin/v1.2.3", revisions[2])
    output = repo / "outputs"
    with patch.dict(
        os.environ,
        GITHUB_OUTPUT=str(output),
        GITHUB_RUN_ID=str(child.id),
        GITHUB_RUN_ATTEMPT="1",
        EXPECTED_TAG_COMMIT=revisions[
            tag_revision if action.get("tag_exists", True) else 2
        ],
        EXPECTED_COMMIT=revisions[child.expected_commit]
        if child.expected_commit is not None
        else "",
        EXPECTED_MANIFEST_SHA256=child.expected_manifest_sha256,
    ):
        result = command("bash", "-e", "-x", "-c", script, cwd=repo)
    return preparation_result(repo, output, result, child.id, revisions)


@pytest.mark.skipif(
    os.name != "posix", reason="The workflow executes with Bash on Ubuntu"
)
@pytest.mark.parametrize(("stage_result", "case"), workflow_cases())
def test_pypi_job_output_append_matches_lean(
    tmp_path: Path,
    mocker: MockerFixture,
    stage_result: str,
    case: WorkflowFixture,
) -> None:
    install_local_commands(tmp_path, mocker)
    repo = tmp_path / "repo"
    repo.mkdir()
    sha = init_history(repo)[1]
    assert re.fullmatch(r"[a-f0-9]{40}", sha)
    outputs = repo / "job-outputs"
    remaining = case["remaining"]
    limit = 512
    prefix = b"prior=existing output\n"
    if remaining is not None:
        prefix = b"prior=" + b"x" * (limit - remaining - len(b"prior=\n")) + b"\n"
    prior = outputs
    if not case["open_ok"]:
        outputs.mkdir()
        prior = outputs / "existing-output"
    prior.write_bytes(prefix)

    assert stage_result in {"cleanup_failed", "staged"}
    mocker.patch.dict(
        os.environ,
        GITHUB_OUTPUT=str(outputs),
        GITHUB_RUN_ID="123",
        GITHUB_RUN_ATTEMPT=str(case["run_attempt"]),
        EXPECTED_TAG_COMMIT=sha,
        STAGE_FIXTURE_CLEANUP="ok" if stage_result == "staged" else "failed",
    )

    jobs = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())["jobs"]
    steps = jobs["pypi-prepare"]["steps"]
    prepare = next(step for step in steps if step.get("id") == "prepare")
    upload = next(
        step
        for step in steps
        if step.get("uses", "").startswith("actions/upload-artifact@")
    )
    assert steps.index(prepare) < steps.index(upload)
    assert upload.get("if", "success()") == "success()"
    assert upload["with"]["name"] == "${{ steps.prepare.outputs.artifact }}"

    bash = ("bash", "-e", "-x", "-c", prepare["run"])
    if remaining is not None:
        # Limit only the subprocess and let Bash report an ordinary write error.
        launcher = (
            "import os, resource, signal, sys\n"
            "limit = int(sys.argv[1])\n"
            "signal.signal(signal.SIGXFSZ, signal.SIG_IGN)\n"
            "resource.setrlimit(resource.RLIMIT_FSIZE, (limit, limit))\n"
            "os.execvp(sys.argv[2], sys.argv[2:])\n"
        )
        bash = (sys.executable, "-c", launcher, str(limit), *bash)
    result = command(*bash, cwd=repo)
    if stage_result == "cleanup_failed":
        assert result.returncode == 23, result.stderr

    files = list((repo / "dist").iterdir())
    assert len(files) == 6
    assert {path.read_bytes() for path in files if path.suffix == ".whl"} == {
        b"wheel fixture"
    }
    assert {path.read_bytes() for path in files if path.suffix == ".attestation"} == {
        b"attestation fixture"
    }
    if not case["open_ok"]:
        assert list(outputs.iterdir()) == [prior]
    retained = prior.read_bytes()
    assert retained.startswith(prefix)
    expected = case["expected"]
    appended = re.sub(r"Z+", lambda marker: sha[: len(marker[0])], expected["appended"])
    assert retained[len(prefix) :] == appended.encode("ascii")
    attempted = "+ echo tag=v1.2.3" in result.stderr or f"{outputs}:" in result.stderr
    assert attempted == expected["append_attempted"], result.stderr
    assert (result.returncode == 0) == expected["success"], result.stderr
    assert (result.returncode == 0) == expected["upload_allowed"]


@pytest.mark.skipif(
    os.name != "posix", reason="The workflow executes on Ubuntu with Bash"
)
@pytest.mark.parametrize("case", dispatch_cases())
def test_release_dispatch_and_captured_checkout_match_lean(
    tmp_path: Path, mocker: MockerFixture, case: Fixture
) -> None:
    assert case["schema"] == 1
    assert case["mode"] == "internal-fixture"
    install_local_commands(tmp_path, mocker)
    parent = tmp_path / "repo"
    parent.mkdir()
    revisions = init_history(parent)
    jobs = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())["jobs"]
    producer = jobs["dispatch-pypi"]["steps"][0]
    assert producer["env"]["TAG"] == "${{ needs.prepare.outputs.tag }}"
    assert producer["env"]["COMMIT"] == "${{ needs.prepare.outputs.commit }}"
    assert (
        producer["env"]["MANIFEST_SHA256"]
        == "${{ needs.publish.outputs.manifest-sha256 }}"
    )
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
    assert consumer["env"]["EXPECTED_COMMIT"] == "${{ inputs.pypi_commit }}"
    assert (
        consumer["env"]["EXPECTED_MANIFEST_SHA256"]
        == "${{ inputs.pypi_manifest_sha256 }}"
    )
    assert preparation["outputs"]["production"] == "${{ inputs.pypi_production }}"
    path = parent / "server.json"
    server: Server = {"main": 1, "attempts": 0, "waiting": [], "runs": []}
    path.write_text(json.dumps(server))
    (parent / "revisions.json").write_text(
        json.dumps({sha: revision for revision, sha in revisions.items()})
    )

    for row in case["trace"]:
        event = row["from"]
        observed: str | dict[str, str | int] | None = None
        match event["action"]:
            case "send":
                with patch.dict(
                    os.environ, DISPATCH_REPLY=event["reply"], COMMIT=revisions[1]
                ):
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
                pending = next(
                    item
                    for item in server["waiting"]
                    if item["attempt"] == event["attempt"]
                )
                server["waiting"].remove(pending)
                if event["accept"]:
                    accept(server, pending)
            case "prepare":
                child = next(
                    child for child in server["runs"] if child["id"] == event["id"]
                )
                observed = prepare_child(
                    parent,
                    revisions,
                    PreparationRun(
                        child["id"],
                        child["checkout"],
                        child["release_commit"],
                        MANIFEST_DIGESTS[child["manifest_sha256"]],
                    ),
                    action=event,
                    script=consumer["run"],
                )
            case "prepare_manual":
                observed = prepare_child(
                    parent,
                    revisions,
                    PreparationRun(123, server["main"], event["expected_commit"]),
                    action=event,
                    script=consumer["run"],
                )
            case _:
                pytest.fail(f"unsupported action {event}")
        path.write_text(json.dumps(server))
        assert observed == row["result"]
        assert server == row["state"]


@pytest.mark.skipif(
    os.name != "posix", reason="The workflow executes on Ubuntu with Bash"
)
@pytest.mark.parametrize("commit", ["", "1234567"])
def test_automatic_dispatch_requires_a_full_build_commit(
    tmp_path: Path, mocker: MockerFixture, commit: str
) -> None:
    install_local_commands(tmp_path, mocker)
    jobs = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())["jobs"]
    dispatch = jobs["dispatch-pypi"]["steps"][0]["run"]
    with patch.dict(os.environ, COMMIT=commit):
        result = command("bash", "-e", "-c", dispatch, cwd=tmp_path)
    assert result.returncode != 0
    assert not (tmp_path / "dispatch-args.json").exists()


@pytest.mark.skipif(
    os.name != "posix", reason="The workflow executes on Ubuntu with Bash"
)
@pytest.mark.parametrize("manifest_sha256", ["", "1" * 63])
def test_automatic_dispatch_requires_published_manifest_sha256(
    tmp_path: Path, mocker: MockerFixture, manifest_sha256: str
) -> None:
    install_local_commands(tmp_path, mocker)
    jobs = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())["jobs"]
    dispatch = jobs["dispatch-pypi"]["steps"][0]["run"]
    with patch.dict(os.environ, COMMIT="a" * 40, MANIFEST_SHA256=manifest_sha256):
        result = command("bash", "-e", "-c", dispatch, cwd=tmp_path)
    assert result.returncode != 0
    assert not (tmp_path / "dispatch-args.json").exists()
