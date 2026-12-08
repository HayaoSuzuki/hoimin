from __future__ import annotations

import json
import os
import shlex
import subprocess
import sys
from pathlib import Path
from typing import TypedDict

import pytest

ROOT = Path(__file__).resolve().parents[1]
CORPUS = ROOT / "formal/HoiminOracle/corpus/release-tag-push.jsonl"
STATE_REF = "refs/heads/hoimin-release-state"

HOOK = """\
import json
import os
import subprocess
import sys
from pathlib import Path

if os.environ.get("HOIMIN_COMPETING_PUSH") == "1":
    sys.exit(0)
arguments = json.loads(Path(sys.argv[1]).read_text())
Path(arguments["commands"]).write_text(sys.stdin.read())
if arguments["competing"]:
    repo_env = subprocess.check_output(
        ["git", "rev-parse", "--local-env-vars"], text=True, timeout=10
    ).splitlines()
    env = {key: value for key, value in os.environ.items() if key not in repo_env}
    env["HOIMIN_COMPETING_PUSH"] = "1"
    subprocess.run(arguments["competing"], env=env, check=True, timeout=10)
    Path(arguments["completed"]).touch()
"""


class Request(TypedDict):
    lease: int | None
    commit: int
    version: int


class Refs(TypedDict):
    frontier: int | None
    tags: dict[str, int]


class RefUpdate(TypedDict):
    ref: str
    old: int | None
    new: int


class Expected(Refs):
    accepted: bool


class Fixture(TypedDict):
    schema: int
    mode: str
    id: str
    advertised: Refs
    request: Request
    intervening: Request | None
    sent: list[RefUpdate]
    expected: Expected


FIXTURES: list[Fixture] = [
    json.loads(line) for line in CORPUS.read_text(encoding="utf-8").splitlines()
]


def git(
    root: Path, *arguments: str, check: bool = True
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(  # noqa: S603 -- test-owned local Git arguments
        ["git", "-C", str(root), *arguments],  # noqa: S607 -- Git is a test prerequisite
        check=check,
        text=True,
        capture_output=True,
        timeout=20,
    )


def push_arguments(request: Request, commits: dict[int, str]) -> list[str]:
    lease = request["lease"]
    expected = commits[lease] if lease is not None else ""
    target = commits[request["commit"]]
    return [
        "push",
        "--atomic",
        f"--force-with-lease={STATE_REF}:{expected}",
        "origin",
        f"{target}:refs/tags/v{request['version']}.0.0",
        f"{target}:{STATE_REF}",
    ]


def repository(tmp_path: Path, advertised: Refs) -> tuple[Path, Path, dict[int, str]]:
    remote = tmp_path / "remote.git"
    checkout = tmp_path / "checkout"
    git(tmp_path, "init", "--bare", str(remote))
    git(tmp_path, "init", "--initial-branch=main", str(checkout))
    git(checkout, "config", "user.name", "Release test")
    git(checkout, "config", "user.email", "release@example.invalid")
    git(checkout, "remote", "add", "origin", str(remote))

    commits: dict[int, str] = {}
    for commit in range(1, 4):
        git(checkout, "commit", "--allow-empty", "-m", str(commit))
        commits[commit] = git(checkout, "rev-parse", "HEAD").stdout.strip()
    refs = [f"{commits[commit]}:{ref}" for ref, commit in advertised["tags"].items()]
    frontier = advertised["frontier"]
    if frontier is not None:
        refs.append(f"{commits[frontier]}:{STATE_REF}")
    git(checkout, "push", "origin", "main", *refs)
    return checkout, remote, commits


def wire_updates(lines: str, ids: dict[str, int]) -> list[RefUpdate]:
    updates: list[RefUpdate] = []
    for line in lines.splitlines():
        old, new, ref = line.split()
        updates.append(
            {
                "ref": ref,
                "old": None if set(old) == {"0"} else ids[old],
                "new": ids[new],
            }
        )
    return sorted(updates, key=lambda update: update["ref"])


@pytest.mark.skipif(
    os.name != "posix", reason="The release job and receive hook use POSIX"
)
@pytest.mark.parametrize("case", FIXTURES, ids=[case["id"] for case in FIXTURES])
def test_atomic_push_matches_lean_commands_and_refs(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, case: Fixture
) -> None:
    assert case["schema"] == 1
    assert case["mode"] == "internal-fixture"
    monkeypatch.setenv("GIT_CONFIG_NOSYSTEM", "1")
    monkeypatch.setenv("GIT_CONFIG_GLOBAL", os.devnull)
    monkeypatch.setenv("LC_ALL", "C")
    monkeypatch.delenv("HOIMIN_COMPETING_PUSH", raising=False)
    checkout, remote, commits = repository(tmp_path, case["advertised"])
    ids = {oid: commit for commit, oid in commits.items()}

    sent = tmp_path / "sent"
    completed = tmp_path / "completed"
    arguments = tmp_path / "hook.json"
    helper = tmp_path / "hook.py"
    competitor = case["intervening"]
    arguments.write_text(
        json.dumps(
            {
                "commands": str(sent),
                "completed": str(completed),
                "competing": [
                    "git",
                    "-C",
                    str(checkout),
                    *push_arguments(competitor, commits),
                ]
                if competitor is not None
                else [],
            }
        ),
        encoding="utf-8",
    )
    helper.write_text(HOOK, encoding="utf-8")
    hook = remote / "hooks" / "pre-receive"
    hook.write_text(
        "#!/bin/sh\nexec "
        + shlex.join([sys.executable, str(helper), str(arguments)])
        + "\n",
        encoding="utf-8",
    )
    hook.chmod(0o755)

    pushed = git(checkout, *push_arguments(case["request"], commits), check=False)

    if competitor is not None:
        assert completed.is_file(), pushed.stderr
    lines = sent.read_text(encoding="utf-8") if sent.exists() else ""
    assert wire_updates(lines, ids) == sorted(
        case["sent"], key=lambda update: update["ref"]
    )

    refs: dict[str, int] = {}
    for line in git(
        checkout, "ls-remote", "origin", "refs/tags/*", STATE_REF
    ).stdout.splitlines():
        oid, ref = line.split()
        refs[ref] = ids[oid]
    assert (pushed.returncode == 0) == case["expected"]["accepted"], pushed.stderr
    if not case["expected"]["accepted"] and not case["sent"]:
        assert "[rejected]" in pushed.stderr
        assert "(stale info)" in pushed.stderr or "(already exists)" in pushed.stderr
    assert refs.pop(STATE_REF, None) == case["expected"]["frontier"]
    assert refs == case["expected"]["tags"]
