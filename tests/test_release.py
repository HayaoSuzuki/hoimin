from __future__ import annotations

import hashlib
import json
import os
import shlex
import shutil
import subprocess
import sys
import tarfile
import tomllib
import zipfile
from collections.abc import Callable
from pathlib import Path
from typing import Any, Literal, NamedTuple, TypedDict
from unittest.mock import create_autospec, patch

import pytest
import yaml
from github_release_gh_fixture import READ_ANNOTATION, READ_TAG, RELEASE_COMMIT
from pytest_mock import MockerFixture
from sbom_fixtures import attach_sboms

from tools import release as automation
from tools.release_draft import release_matches_verified_assets, verified_digests

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "tools/release.py"
VERSION_FILES = ("Cargo.toml", "Cargo.lock", "pyproject.toml", "uv.lock")


@pytest.mark.parametrize(
    ("job", "entrypoint"),
    [
        ("reserve", "Reserve release tag"),
        ("windows-wheel", "Set release version in manifests and lockfiles"),
        ("linux-wheel", "Set release version in manifests and lockfiles"),
        ("macos-wheel", "Set release version in manifests and lockfiles"),
    ],
)
def test_release_bootstrap_installs_tooling_before_use(
    job: str, entrypoint: str
) -> None:
    workflow = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())
    steps = workflow["jobs"][job]["steps"]
    names = [step.get("name") for step in steps]

    installation = names.index("Install internal Python tooling")
    invocation = names.index(entrypoint)

    assert installation < invocation
    assert steps[installation]["run"] == (
        "uv sync --frozen --only-group internal-tooling --no-install-project"
    )
    assert (
        "uv run --frozen --no-sync python tools/release.py" in steps[invocation]["run"]
    )


def command(*args: str, cwd: Path) -> subprocess.CompletedProcess[str]:
    return subprocess.run(  # noqa: S603
        args, cwd=cwd, capture_output=True, text=True, check=False, timeout=30
    )


def release(root: Path, *args: str) -> subprocess.CompletedProcess[str]:
    return command(sys.executable, str(SCRIPT), "--root", str(root), *args, cwd=root)


def git(root: Path, *args: str) -> str:
    result = command("git", *args, cwd=root)
    assert result.returncode == 0, result.stderr
    return result.stdout.strip()


@pytest.fixture
def repository(tmp_path: Path, mocker: MockerFixture) -> Path:
    mocker.patch.dict(os.environ, {"GIT_CONFIG_NOSYSTEM": "1"})
    mocker.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull})
    root = tmp_path / "checkout"
    root.mkdir()
    for name in VERSION_FILES:
        shutil.copyfile(ROOT / name, root / name)
    # Keep tag-allocation scenarios independent of the release being prepared.
    automation.set_version(root, "0.1.0")
    git(root, "init", "--initial-branch=main")
    git(root, "config", "user.name", "Release test")
    git(root, "config", "user.email", "release@example.invalid")
    git(root, "add", "--", *VERSION_FILES)
    git(root, "commit", "-m", "initial")
    remote = tmp_path / "remote.git"
    git(tmp_path, "init", "--bare", str(remote))
    git(root, "remote", "add", "origin", str(remote))
    git(root, "push", "origin", "main")
    return root


def test_tags_are_remote_reserved_monotonic_and_reused(repository: Path) -> None:
    first = git(repository, "rev-parse", "HEAD")

    result = release(repository, "tag", "--commit", first)
    remote_tags = git(repository, "ls-remote", "--tags", "origin")
    git(repository, "commit", "--allow-empty", "-m", "second")
    second = git(repository, "rev-parse", "HEAD")
    second_release = release(repository, "tag", "--commit", second)
    reused_release = release(repository, "tag", "--commit", first)

    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "v0.1.0"
    assert remote_tags.startswith(first)
    assert second_release.stdout.strip() == "v0.1.1"
    assert reused_release.stdout.strip() == "v0.1.0"


def test_tags_ignore_previews_and_peel_annotated_tags(repository: Path) -> None:
    commit = git(repository, "rev-parse", "HEAD")
    git(repository, "tag", "-a", "v2.3.9", "-m", "release")
    git(repository, "tag", "v99.0.0-dev.1")
    git(repository, "push", "origin", "--tags")

    reused_release = release(repository, "tag", "--commit", commit)
    git(repository, "commit", "--allow-empty", "-m", "next")
    commit = git(repository, "rev-parse", "HEAD")
    next_release = release(repository, "tag", "--commit", commit)

    assert reused_release.stdout.strip() == "v2.3.9"
    assert next_release.stdout.strip() == "v2.3.10"


def test_failed_tag_push_cannot_claim_success(repository: Path) -> None:
    remote = Path(git(repository, "remote", "get-url", "origin"))
    hook = remote / "hooks/pre-receive"
    hook.write_text("#!/bin/sh\nexit 1\n")
    hook.chmod(0o755)
    result = release(
        repository, "tag", "--commit", git(repository, "rev-parse", "HEAD")
    )

    assert result.returncode != 0
    assert not result.stdout.strip()
    observed_result = git(repository, "ls-remote", "--tags", "origin")

    assert not observed_result


@pytest.fixture
def push_competitor(
    mocker: MockerFixture,
) -> Callable[[Callable[[], None]], None]:
    original_git_spec = automation.git

    def install(compete: Callable[[], None]) -> None:
        original_git = automation.git
        effects = iter([compete])

        def no_competition() -> None:
            pass

        def competing_git(
            root: Path, *args: str, check: bool = True
        ) -> subprocess.CompletedProcess[str]:
            def compete_once() -> None:
                next(effects, no_competition)()

            effects_for_command = {"push": compete_once}
            effects_for_command.get(args[0], no_competition)()
            return original_git(root, *args, check=check)

        mocker.patch.object(
            automation,
            "git",
            create_autospec(original_git_spec, side_effect=competing_git),
        )

    return install


def test_tag_collision_retries_without_replacing_other_commit(
    repository: Path, push_competitor: Callable[[Callable[[], None]], None]
) -> None:
    first = git(repository, "rev-parse", "HEAD")
    git(repository, "commit", "--allow-empty", "-m", "second")
    second = git(repository, "rev-parse", "HEAD")
    original_git = automation.git

    def compete() -> None:
        original_git(repository, "push", "origin", f"{first}:refs/tags/v0.1.0")

    push_competitor(compete)

    tag = automation.reserve_tag(repository, second)

    tags = automation.remote_tags(repository)

    assert tag == "v0.1.1"
    assert tags == {"v0.1.0": first, "v0.1.1": second}


def test_delayed_older_commit_is_skipped_without_creating_a_tag(
    repository: Path,
) -> None:
    older = git(repository, "rev-parse", "HEAD")
    git(repository, "commit", "--allow-empty", "-m", "newer")
    newer = git(repository, "rev-parse", "HEAD")

    tag = automation.reserve_tag(repository, newer)

    result = release(repository, "tag", "--commit", older)

    tags = automation.remote_tags(repository)

    assert tag == "v0.1.0"
    assert result.returncode == 0, result.stderr
    assert not result.stdout.strip()
    assert "Skipping release" in result.stderr
    assert tags == {"v0.1.0": newer}


def test_newer_commit_winning_tag_race_prevents_older_retry(
    repository: Path, push_competitor: Callable[[Callable[[], None]], None]
) -> None:
    older = git(repository, "rev-parse", "HEAD")
    git(repository, "commit", "--allow-empty", "-m", "newer")
    newer = git(repository, "rev-parse", "HEAD")
    original_git = automation.git

    def compete() -> None:
        original_git(repository, "push", "origin", f"{newer}:refs/tags/v0.1.0")

    push_competitor(compete)

    tag = automation.reserve_tag(repository, older)

    tags = automation.remote_tags(repository)

    assert tag is None
    assert tags == {"v0.1.0": newer}


class ReservationRace(NamedTuple):
    competing_role: str
    reserving_role: str
    competing_tag: str
    expected_tag: str | None
    expected_roles: dict[str, str]


@pytest.mark.parametrize(
    "race",
    [
        pytest.param(
            ReservationRace("newer", "older", "v1.0.0", None, {"v1.0.0": "newer"}),
            id="newer-wins",
        ),
        pytest.param(
            ReservationRace(
                "older",
                "newer",
                "v2.0.0",
                "v2.0.1",
                {"v2.0.0": "older", "v2.0.1": "newer"},
            ),
            id="older-wins",
        ),
    ],
)
def test_different_version_floors_share_atomic_reservation(
    repository: Path,
    tmp_path: Path,
    push_competitor: Callable[[Callable[[], None]], None],
    race: ReservationRace,
) -> None:
    automation.set_version(repository, "2.0.0")
    git(repository, "commit", "-am", "raise floor")
    older = git(repository, "rev-parse", "HEAD")

    automation.set_version(repository, "1.0.0")
    git(repository, "commit", "-am", "lower floor")
    newer = git(repository, "rev-parse", "HEAD")
    other = tmp_path / "older-checkout"
    git(tmp_path, "clone", str(repository), str(other))
    git(other, "checkout", older)
    git(
        other,
        "remote",
        "set-url",
        "origin",
        git(repository, "remote", "get-url", "origin"),
    )
    checkouts = {"older": other, "newer": repository}
    commits = {"older": older, "newer": newer}

    def compete() -> None:
        reserved = automation.reserve_tag(
            checkouts[race.competing_role], commits[race.competing_role]
        )
        assert reserved == race.competing_tag

    push_competitor(compete)

    tag = automation.reserve_tag(
        checkouts[race.reserving_role], commits[race.reserving_role]
    )

    tags = automation.remote_tags(repository)

    assert tag == race.expected_tag
    assert tags == {tag: commits[role] for tag, role in race.expected_roles.items()}
    observed_result = git(
        repository, "ls-remote", "origin", "refs/heads/hoimin-release-state"
    )

    assert observed_result.split()[0] == newer


def test_rejected_state_update_does_not_leave_a_version_tag(repository: Path) -> None:
    remote = Path(git(repository, "remote", "get-url", "origin"))
    hook = remote / "hooks/update"
    hook.write_text(
        '#!/bin/sh\nif [ "$1" = "refs/heads/hoimin-release-state" ]; then exit 1; fi\n'
    )
    hook.chmod(0o755)
    result = release(
        repository, "tag", "--commit", git(repository, "rev-parse", "HEAD")
    )

    release_state = automation.remote_release_state(repository)

    assert result.returncode != 0
    assert release_state == ({}, "")


class TagSnapshotExpectation(TypedDict):
    reads: int
    outcome: Literal["reserved", "reused", "superseded", "exhausted"]
    tag: str | None


class TagSnapshot(TypedDict):
    schema: int
    mode: str
    id: str
    completes: bool
    prior_tag: bool
    target_prior: bool
    expected: TagSnapshotExpectation


def tag_snapshot_cases() -> list[TagSnapshot]:
    corpus = ROOT / "formal/HoiminOracle/corpus/release-tag-snapshot.jsonl"
    return [
        json.loads(line) for line in corpus.read_text(encoding="utf-8").splitlines()
    ]


@pytest.mark.parametrize("case", tag_snapshot_cases(), ids=lambda case: case["id"])
def test_reservation_matches_lean_for_partial_ref_listings(
    repository: Path, mocker: MockerFixture, case: TagSnapshot
) -> None:
    assert case["schema"] == 1
    assert case["mode"] == "internal-fixture"
    prior = git(repository, "rev-parse", "HEAD")
    if case["prior_tag"]:
        git(repository, "push", "origin", f"{prior}:refs/tags/v1.0.0")
    automation.set_version(repository, "2.0.0")
    git(repository, "commit", "-am", "older floor")
    older = git(repository, "rev-parse", "HEAD")
    automation.set_version(repository, "1.0.0")
    git(repository, "commit", "-am", "newer floor")
    newer = git(repository, "rev-parse", "HEAD")
    target = prior if case["target_prior"] else newer
    # Expose the two refs in separate Git operations to control the point at
    # which ls-remote observes the first half of the older transaction.
    git(repository, "push", "origin", f"{older}:{automation.RELEASE_STATE_REF}")
    original_git = automation.git
    remote_reads = 0
    pushes: list[str] = []

    def read_remote(
        root: Path, *args: str, check: bool = True
    ) -> subprocess.CompletedProcess[str]:
        nonlocal remote_reads
        result = original_git(root, *args, check=check)
        if args[0] == "ls-remote":
            remote_reads += 1
            if remote_reads == 1 and case["completes"]:
                git(repository, "push", "origin", f"{older}:refs/tags/v2.0.0")
        if args[0] == "push":
            pushes.append(args[-2])
        return result

    mocker.patch.object(automation, "TAG_ATTEMPTS", 2)
    mocker.patch.object(automation, "git", side_effect=read_remote)

    expected = case["expected"]
    if expected["outcome"] == "exhausted":
        with pytest.raises(RuntimeError, match="could not reserve a release tag"):
            automation.reserve_tag(repository, target)
    else:
        assert automation.reserve_tag(repository, target) == expected["tag"]
    assert remote_reads == expected["reads"]
    assert pushes == (
        [f"{target}:refs/tags/{expected['tag']}"]
        if expected["outcome"] == "reserved"
        else []
    )


def test_divergent_history_cannot_get_newer_stable_tag(repository: Path) -> None:
    base = git(repository, "rev-parse", "HEAD")
    git(repository, "commit", "--allow-empty", "-m", "released")
    released = git(repository, "rev-parse", "HEAD")

    tag = automation.reserve_tag(repository, released)

    git(repository, "checkout", "-b", "divergent", base)
    git(repository, "commit", "--allow-empty", "-m", "different history")

    next_tag = automation.reserve_tag(repository, git(repository, "rev-parse", "HEAD"))

    tags = automation.remote_tags(repository)

    assert tag == "v0.1.0"
    assert next_tag is None
    assert tags == {"v0.1.0": released}


def test_tag_ancestry_fetches_new_remote_objects(
    repository: Path, tmp_path: Path
) -> None:
    older = git(repository, "rev-parse", "HEAD")
    other = tmp_path / "other"
    git(tmp_path, "clone", "--branch", "main", str(repository), str(other))
    git(other, "config", "user.name", "Release test")
    git(other, "config", "user.email", "release@example.invalid")
    git(
        other,
        "remote",
        "set-url",
        "origin",
        git(repository, "remote", "get-url", "origin"),
    )
    git(other, "commit", "--allow-empty", "-m", "newer elsewhere")
    newer = git(other, "rev-parse", "HEAD")

    tag = automation.reserve_tag(other, newer)

    next_tag = automation.reserve_tag(repository, older)

    tags = automation.remote_tags(repository)

    assert tag == "v0.1.0"
    assert next_tag is None
    assert tags == {"v0.1.0": newer}


def test_ancestry_errors_are_not_reported_as_successful_skips(
    repository: Path, mocker: MockerFixture
) -> None:
    original_git_spec = automation.git
    tag = automation.reserve_tag(repository, git(repository, "rev-parse", "HEAD"))

    git(repository, "commit", "--allow-empty", "-m", "next")
    original_git = automation.git

    def broken_ancestry(
        root: Path, *args: str, check: bool = True
    ) -> subprocess.CompletedProcess[str]:
        commands = {
            "merge-base": lambda: subprocess.CompletedProcess(
                args, 128, "", "corrupt history"
            )
        }
        return commands.get(args[0], lambda: original_git(root, *args, check=check))()

    mocker.patch.object(
        automation,
        "git",
        create_autospec(original_git_spec, side_effect=broken_ancestry),
    )

    with pytest.raises(subprocess.CalledProcessError):
        automation.reserve_tag(repository, git(repository, "rev-parse", "HEAD"))

    assert tag == "v0.1.0"


def test_shallow_checkout_is_deepened_before_ancestry_check(
    repository: Path, tmp_path: Path
) -> None:
    first = git(repository, "rev-parse", "HEAD")

    tag = automation.reserve_tag(repository, first)

    git(repository, "commit", "--allow-empty", "-m", "newer")
    newer = git(repository, "rev-parse", "HEAD")
    git(repository, "push", "origin", "main")
    remote = Path(git(repository, "remote", "get-url", "origin"))
    shallow = tmp_path / "shallow"
    git(
        tmp_path,
        "clone",
        "--depth=1",
        "--branch",
        "main",
        remote.as_uri(),
        str(shallow),
    )

    shallow_before = git(shallow, "rev-parse", "--is-shallow-repository")

    next_tag = automation.reserve_tag(shallow, newer)

    shallow_after = git(shallow, "rev-parse", "--is-shallow-repository")

    assert tag == "v0.1.0"
    assert next_tag == "v0.1.1"
    assert shallow_before == "true"
    assert shallow_after == "false"


def test_shallow_origin_cannot_turn_unknown_ancestry_into_skip(
    repository: Path, tmp_path: Path
) -> None:
    released = git(repository, "rev-parse", "HEAD")
    git(repository, "commit", "--allow-empty", "-m", "missing parent")
    git(repository, "commit", "--allow-empty", "-m", "release candidate")
    candidate = git(repository, "rev-parse", "HEAD")
    assert git(repository, "merge-base", "--is-ancestor", released, candidate) == ""
    origin = tmp_path / "shallow-origin.git"
    git(tmp_path, "clone", "--bare", "--depth=1", repository.as_uri(), str(origin))
    git(origin, "fetch", repository.as_uri(), f"{released}:refs/tags/v0.1.0")
    checkout = tmp_path / "candidate"
    git(tmp_path, "clone", origin.as_uri(), str(checkout))

    with pytest.raises(RuntimeError, match=r"release ancestry.*shallow"):
        automation.reserve_tag(checkout, candidate)

    assert automation.remote_release_state(checkout) == ({"v0.1.0": released}, "")


class AncestryCase(TypedDict):
    schema: int
    mode: str
    id: str
    parents: list[list[int]]
    candidate: int
    released: int
    cuts: list[int]
    full_ancestor: bool
    visible_ancestor: bool
    reachable_cuts: list[int]
    verdict: Literal["eligible", "skipped", "incomplete"]


def release_ancestry_cases() -> list[AncestryCase]:
    corpus = ROOT / "formal/HoiminOracle/corpus/release-ancestry.jsonl"
    return [
        json.loads(line) for line in corpus.read_text(encoding="utf-8").splitlines()
    ]


@pytest.mark.parametrize("case", release_ancestry_cases(), ids=lambda case: case["id"])
def test_release_ancestry_matches_lean_on_git_histories(
    repository: Path, tmp_path: Path, case: AncestryCase
) -> None:
    assert case["schema"] == 1
    assert case["mode"] == "internal-fixture"
    commits = [git(repository, "rev-parse", "HEAD")]
    tree = git(repository, "rev-parse", "HEAD^{tree}")
    assert case["parents"][0] == []
    for index, parents in enumerate(case["parents"][1:], 1):
        links = [arg for parent in parents for arg in ("-p", commits[parent])]
        oid = git(repository, "commit-tree", tree, *links, "-m", str(index))
        commits.append(oid)
        git(repository, "update-ref", f"refs/heads/history-{index}", oid)

    candidate, released = commits[case["candidate"]], commits[case["released"]]
    comparison = ("git", "merge-base", "--is-ancestor", released, candidate)
    assert command(*comparison, cwd=repository).returncode == int(
        not case["full_ancestor"]
    )
    origin = tmp_path / "history.git"
    git(tmp_path, "clone", "--bare", repository.as_uri(), str(origin))
    for cut in case["cuts"]:
        git(origin, "fetch", "--depth=1", repository.as_uri(), commits[cut])
    checkout = tmp_path / "candidate"
    git(tmp_path, "clone", origin.as_uri(), str(checkout))

    if case["verdict"] == "incomplete":
        with pytest.raises(RuntimeError, match=r"release ancestry.*shallow"):
            automation.follows_commit(checkout, candidate, released)
    else:
        assert automation.follows_commit(checkout, candidate, released) == (
            case["verdict"] == "eligible"
        )

    visible = command(*comparison, cwd=checkout)
    assert visible.returncode == int(not case["visible_ancestor"])
    roots = git(checkout, "rev-list", "--max-parents=0", candidate, "--").splitlines()
    reachable_cuts = [cut for cut in case["cuts"] if commits[cut] in roots]
    assert reachable_cuts == case["reachable_cuts"]


@pytest.fixture
def prepare_workflow(tmp_path: Path, mocker: MockerFixture) -> dict[str, Any]:
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    (fake_bin / "python").symlink_to(sys.executable)
    # Exercise the workflow shell without invoking uv's environment management.
    uv = fake_bin / "uv"
    uv.write_text(
        '#!/bin/sh\nset -eu\n[ "$1 $2 $3" = "run --frozen --no-sync" ]\n'
        'shift 3\nexec "$@"\n'
    )
    uv.chmod(0o755)
    (tmp_path / "tools").mkdir()
    (tmp_path / "tools/release.py").write_text(
        "import os, sys\n"
        "mode = os.environ['RELEASE_TEST_MODE']\n"
        "if mode == 'release': print('v1.2.3')\n"
        "if mode == 'error': sys.exit(23)\n"
    )
    (tmp_path / "Cargo.toml").write_text('[workspace.package]\nversion = "0.1.0"\n')
    mocker.patch.dict(
        os.environ, {"PATH": str(fake_bin) + os.pathsep + os.environ["PATH"]}
    )
    mocker.patch.dict(os.environ, {"PUBLISH": "true"})
    mocker.patch.dict(os.environ, {"COMMIT": "a" * 40})
    mocker.patch.dict(os.environ, {"GITHUB_RUN_ID": "123"})
    return yaml.safe_load(
        (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
    )


@pytest.fixture
def reserve_script(prepare_workflow: dict[str, Any]) -> str:
    script = next(
        step["run"]
        for step in prepare_workflow["jobs"]["reserve"]["steps"]
        if step.get("id") == "tag"
    )
    assert isinstance(script, str)
    return script


@pytest.fixture
def prepare_script(prepare_workflow: dict[str, Any]) -> str:
    script = next(
        step["run"]
        for step in prepare_workflow["jobs"]["prepare"]["steps"]
        if step.get("id") == "version"
    )
    assert isinstance(script, str)
    return script


@pytest.mark.skipif(os.name != "posix", reason="GitHub prepare job uses Ubuntu bash")
def test_reservation_error_stops_before_preparation(
    tmp_path: Path, mocker: MockerFixture, reserve_script: str
) -> None:
    mocker.patch.dict(os.environ, {"RELEASE_TEST_MODE": "error"})
    reserve_output = tmp_path / "reserve-output"
    mocker.patch.dict(os.environ, {"GITHUB_OUTPUT": str(reserve_output)})

    result = command("bash", "-e", "-o", "pipefail", "-c", reserve_script, cwd=tmp_path)

    assert result.returncode != 0
    assert not reserve_output.exists()
    assert not (tmp_path / "output").exists()


@pytest.mark.skipif(os.name != "posix", reason="GitHub prepare job uses Ubuntu bash")
def test_skipped_reservation_prevents_preparation(
    tmp_path: Path,
    mocker: MockerFixture,
    prepare_workflow: dict[str, Any],
    reserve_script: str,
) -> None:
    mocker.patch.dict(os.environ, {"RELEASE_TEST_MODE": "skip"})
    reserve_output = tmp_path / "reserve-output"
    mocker.patch.dict(os.environ, {"GITHUB_OUTPUT": str(reserve_output)})

    result = command("bash", "-e", "-o", "pipefail", "-c", reserve_script, cwd=tmp_path)

    reserved_tag = dict(
        line.split("=", 1) for line in reserve_output.read_text().splitlines()
    )["tag"]

    assert result.returncode == 0, result.stderr
    assert reserved_tag == ""
    assert (
        "needs.reserve.outputs.tag != ''" in prepare_workflow["jobs"]["prepare"]["if"]
    )
    assert not (tmp_path / "output").exists()


@pytest.mark.skipif(os.name != "posix", reason="GitHub prepare job uses Ubuntu bash")
def test_release_preparation_uses_reserved_tag(
    tmp_path: Path,
    mocker: MockerFixture,
    reserve_script: str,
    prepare_script: str,
) -> None:
    mocker.patch.dict(os.environ, {"RELEASE_TEST_MODE": "release"})
    reserve_output = tmp_path / "reserve-output"
    mocker.patch.dict(os.environ, {"GITHUB_OUTPUT": str(reserve_output)})

    reserved = command(
        "bash", "-e", "-o", "pipefail", "-c", reserve_script, cwd=tmp_path
    )

    reserved_tag = dict(
        line.split("=", 1) for line in reserve_output.read_text().splitlines()
    )["tag"]
    mocker.patch.dict(os.environ, {"RESERVED_TAG": reserved_tag})
    output = tmp_path / "output"
    mocker.patch.dict(os.environ, {"GITHUB_OUTPUT": str(output)})

    result = command("bash", "-e", "-o", "pipefail", "-c", prepare_script, cwd=tmp_path)

    values = dict(line.split("=", 1) for line in output.read_text().splitlines())

    assert reserved.returncode == 0, reserved.stderr
    assert reserved_tag == "v1.2.3"
    assert result.returncode == 0, result.stderr
    assert values["publish"] == "true"
    assert values["commit"] == "a" * 40
    assert values["tag"] == "v1.2.3"
    assert values["version"] == "1.2.3"


@pytest.mark.skipif(os.name != "posix", reason="GitHub prepare job uses Ubuntu bash")
def test_preview_preparation_uses_run_version(
    tmp_path: Path, mocker: MockerFixture, prepare_script: str
) -> None:
    mocker.patch.dict(os.environ, {"RELEASE_TEST_MODE": "preview"})
    mocker.patch.dict(os.environ, {"PUBLISH": "false"})
    mocker.patch.dict(os.environ, {"RESERVED_TAG": ""})
    output = tmp_path / "output"
    mocker.patch.dict(os.environ, {"GITHUB_OUTPUT": str(output)})

    result = command("bash", "-e", "-o", "pipefail", "-c", prepare_script, cwd=tmp_path)

    values = dict(line.split("=", 1) for line in output.read_text().splitlines())

    assert result.returncode == 0, result.stderr
    assert values["publish"] == "false"
    assert values["commit"] == "a" * 40
    assert values["tag"] == "v0.1.0-dev.123"
    assert values["version"] == "0.1.0-dev.123"


def test_tag_push_with_lost_response_is_recovered(
    repository: Path, mocker: MockerFixture
) -> None:
    original_git_spec = automation.git
    commit = git(repository, "rev-parse", "HEAD")
    original_git = automation.git

    def lost_response(
        root: Path, *args: str, check: bool = True
    ) -> subprocess.CompletedProcess[str]:
        result = original_git(root, *args, check=check)
        responses = {
            "push": subprocess.CompletedProcess(result.args, 1, "", "lost response")
        }
        return responses.get(args[0], result)

    mocker.patch.object(
        automation, "git", create_autospec(original_git_spec, side_effect=lost_response)
    )

    tag = automation.reserve_tag(repository, commit)

    tags = automation.remote_tags(repository)

    assert tag == "v0.1.0"
    assert tags == {"v0.1.0": commit}


class TimeoutExpectation(TypedDict):
    result: Literal["reserved", "exhausted", "read_failed"]
    commands: list[str]
    installed: bool


class TagPushTimeout(TypedDict):
    schema: int
    mode: str
    id: str
    attempts: int
    applied: bool
    readable: bool
    expected: TimeoutExpectation


def tag_push_timeout_cases() -> list[TagPushTimeout]:
    corpus = ROOT / "formal/HoiminOracle/corpus/release-tag-timeout.jsonl"
    return [
        json.loads(line) for line in corpus.read_text(encoding="utf-8").splitlines()
    ]


@pytest.mark.parametrize("case", tag_push_timeout_cases(), ids=lambda case: case["id"])
def test_tag_push_timeout_reconciles_remote_state_from_lean(
    repository: Path, mocker: MockerFixture, case: TagPushTimeout
) -> None:
    assert case["schema"] == 1
    assert case["mode"] == "internal-fixture"
    commit = git(repository, "rev-parse", "HEAD")
    original_git = automation.git
    commands: list[str] = []

    def timeout_command(
        root: Path, *args: str, check: bool = True
    ) -> subprocess.CompletedProcess[str]:
        commands.append(args[0])
        if args[0] == "push" and commands.count("push") == 1:
            if case["applied"]:
                original_git(root, *args)
            raise subprocess.TimeoutExpired(args, 120)
        if (
            not case["readable"]
            and args[0] == "ls-remote"
            and commands.count("ls-remote") == 2
        ):
            raise subprocess.TimeoutExpired(args, 120)
        return original_git(root, *args, check=check)

    mocker.patch.object(automation, "TAG_ATTEMPTS", case["attempts"])
    mocker.patch.object(automation, "git", side_effect=timeout_command)

    expected = case["expected"]
    if expected["result"] == "exhausted":
        with pytest.raises(RuntimeError, match="could not reserve a release tag"):
            automation.reserve_tag(repository, commit)
    elif expected["result"] == "read_failed":
        with pytest.raises(subprocess.TimeoutExpired) as error:
            automation.reserve_tag(repository, commit)
        assert error.value.cmd[0] == "ls-remote"
    else:
        assert automation.reserve_tag(repository, commit) == "v0.1.0"

    assert [name for name in commands if name in {"ls-remote", "push"}] == expected[
        "commands"
    ]
    tags, frontier = automation.remote_release_state(repository)
    assert (tags, frontier) == (
        ({"v0.1.0": commit}, commit) if expected["installed"] else ({}, "")
    )


@pytest.mark.parametrize("version", ["0.2.0", "1.0.0"])
def test_workspace_version_can_raise_release_floor(
    repository: Path, version: str
) -> None:
    git(repository, "tag", "v0.1.19")
    git(repository, "push", "origin", "--tags")

    version_result = release(repository, "set-version", version)
    git(repository, "commit", "-am", "raise release floor")
    commit = git(repository, "rev-parse", "HEAD")

    tag_result = release(repository, "tag", "--commit", commit)

    assert version_result.returncode == 0
    assert tag_result.stdout.strip() == f"v{version}"


@pytest.mark.parametrize("version", ["1.2.3", "1.2.3-dev.123"])
def test_version_updates_manifests_and_both_lockfiles(
    repository: Path, version: str
) -> None:
    lockfiles = {
        "Cargo.lock": (
            {"hoimin-budget-math", "hoimin-core", "hoimin-cli", "hoimin-python"},
            version,
        ),
        "uv.lock": ({"hoimin"}, version.replace("-dev.", ".dev")),
    }
    original_packages = {
        name: tomllib.loads((ROOT / name).read_text(encoding="utf-8"))["package"]
        for name in lockfiles
    }
    updates = {
        name: {package: {"version": expected_version} for package in packages}
        for name, (packages, expected_version) in lockfiles.items()
    }
    expected_packages = {
        name: [package | updates[name].get(package["name"], {}) for package in packages]
        for name, packages in original_packages.items()
    }

    result = release(repository, "set-version", version)

    documents = {
        name: tomllib.loads((repository / name).read_text(encoding="utf-8"))
        for name in VERSION_FILES
    }
    assert result.returncode == 0, result.stderr
    assert documents["Cargo.toml"]["workspace"]["package"]["version"] == version
    assert documents["pyproject.toml"]["project"]["version"] == version.replace(
        "-dev.", ".dev"
    )
    assert {name: documents[name]["package"] for name in lockfiles} == expected_packages


@pytest.mark.parametrize("version", ["v1.2.3", "01.2.3", "1.2", "1.2.3\n", "1.2.3;id"])
def test_invalid_version_leaves_files_untouched(repository: Path, version: str) -> None:
    before = {name: (repository / name).read_bytes() for name in VERSION_FILES}

    result = release(repository, "set-version", version)

    assert result.returncode != 0
    assert {name: (repository / name).read_bytes() for name in VERSION_FILES} == before


def test_incomplete_metadata_is_rejected_before_any_write(repository: Path) -> None:
    (repository / "uv.lock").write_text("version = 1\n")
    before = {name: (repository / name).read_bytes() for name in VERSION_FILES}

    result = release(repository, "set-version", "1.2.3")

    assert result.returncode != 0
    assert {name: (repository / name).read_bytes() for name in VERSION_FILES} == before


def package_inputs(
    tmp_path: Path, platform: str, binary_name: str
) -> tuple[Path, dict[str, bytes], subprocess.CompletedProcess[str]]:
    binary = tmp_path / binary_name
    binary.write_bytes(b"executable payload")
    binary.chmod(0o755)
    (tmp_path / "README.md").write_text("usage")
    notices = {
        "LICENSE": b"project license terms\n",
        "vendor/ruff_python_parser/LICENSE": b"third-party license terms\n",
        "licenses/zstandard.txt": b"Zstandard license terms\n",
    }
    for name, content in notices.items():
        path = tmp_path / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content)
    result = release(
        tmp_path,
        "package",
        "--binary",
        str(binary),
        "--platform",
        platform,
        "--version",
        "1.2.3",
        "--directory",
        str(tmp_path / "dist"),
    )

    return binary, notices, result


def test_zip_archive_contains_executable_readme_and_licenses(tmp_path: Path) -> None:
    prefix = "hoimin-v1.2.3-windows-x86_64"

    binary, notices, result = package_inputs(tmp_path, "windows-x86_64", "hoimin.exe")

    (archive,) = (tmp_path / "dist").iterdir()
    with zipfile.ZipFile(archive) as zipped:
        members = set(zipped.namelist())
        executable_bytes = zipped.read(binary.name)
        notice_bytes = {name: zipped.read(name) for name in notices}

    assert result.returncode == 0, result.stderr
    assert archive.name == prefix + ".zip"
    assert members == {binary.name, "README.md", *notices}
    assert executable_bytes == binary.read_bytes()
    assert notice_bytes == notices


@pytest.mark.parametrize("platform", ["linux-x86_64", "macos-aarch64"])
def test_tar_archive_contains_executable_readme_and_licenses(
    tmp_path: Path, platform: str
) -> None:
    prefix = f"hoimin-v1.2.3-{platform}"

    binary, notices, result = package_inputs(tmp_path, platform, "hoimin")

    (archive,) = (tmp_path / "dist").iterdir()
    with tarfile.open(archive) as packed:
        members = set(packed.getnames())
        executable_mode = packed.getmember(binary.name).mode
        contents = packed.extractfile(binary.name)
        assert contents is not None
        executable_bytes = contents.read()
        extracted_notices = {name: packed.extractfile(name) for name in notices}
        notice_bytes = {
            name: notice.read()
            for name, notice in extracted_notices.items()
            if notice is not None
        }

    assert result.returncode == 0, result.stderr
    assert archive.name == prefix + ".tar.gz"
    assert members == {binary.name, "README.md", *notices}
    assert executable_mode & 0o111
    assert executable_bytes == binary.read_bytes()
    assert all(notice is not None for notice in extracted_notices.values())
    assert notice_bytes == notices


def release_assets(directory: Path) -> list[Path]:
    names = [
        "hoimin-v1.2.3-windows-x86_64.zip",
        "hoimin-v1.2.3-linux-x86_64.tar.gz",
        "hoimin-v1.2.3-macos-aarch64.tar.gz",
        "hoimin-1.2.3-py3-none-win_amd64.whl",
        "hoimin-1.2.3-py3-none-manylinux_2_17_x86_64.manylinux2014_x86_64.whl",
        "hoimin-1.2.3-py3-none-macosx_11_0_arm64.whl",
    ]
    paths = [directory / name for name in names]
    for path in paths:
        path.write_bytes(path.name.encode())
    return paths


def test_checksums_cover_exactly_all_platform_assets(tmp_path: Path) -> None:
    assets = release_assets(tmp_path)
    assets += attach_sboms(assets)
    result = release(
        tmp_path,
        "checksums",
        "--directory",
        str(tmp_path),
        "--version",
        "1.2.3",
        "--commit",
        "a" * 40,
    )

    assert result.returncode == 0, result.stderr
    assert (tmp_path / "SHA256SUMS").read_text() == "".join(
        f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.name}\n"
        for path in sorted(assets)
    )


@pytest.mark.parametrize(
    ("damage_checksums", "succeeds", "diagnostic"),
    [
        pytest.param(lambda _sums: None, True, "", id="none"),
        pytest.param(
            lambda sums: sums.unlink(), False, "SHA256SUMS does not match", id="missing"
        ),
        pytest.param(
            lambda sums: sums.write_bytes(b"0" + sums.read_bytes()[1:]),
            False,
            "SHA256SUMS does not match",
            id="digest",
        ),
        pytest.param(
            lambda sums: sums.write_bytes(sums.read_bytes().replace(b"\n", b"\r\n")),
            False,
            "SHA256SUMS does not match",
            id="crlf",
        ),
        pytest.param(
            lambda sums: sums.write_bytes(sums.read_bytes() + b"unexpected\n"),
            False,
            "SHA256SUMS does not match",
            id="extra",
        ),
    ],
)
def test_verifying_checksums_never_repairs_downloaded_bytes(
    tmp_path: Path,
    damage_checksums: Callable[[Path], object],
    *,
    succeeds: bool,
    diagnostic: str,
) -> None:
    assets = release_assets(tmp_path)
    attach_sboms(assets)
    arguments = (
        "checksums",
        "--directory",
        str(tmp_path),
        "--version",
        "1.2.3",
        "--commit",
        "a" * 40,
    )

    initial_result = release(tmp_path, *arguments)
    sums = tmp_path / "SHA256SUMS"
    damage_checksums(sums)
    before = {path.name: path.read_bytes() for path in tmp_path.iterdir()}
    result = release(tmp_path, *arguments, "--verify")

    assert initial_result.returncode == 0
    assert (result.returncode == 0) == succeeds, result.stderr
    assert diagnostic in result.stderr

    assert {path.name: path.read_bytes() for path in tmp_path.iterdir()} == before


@pytest.mark.parametrize(
    "damage_assets",
    [
        pytest.param(lambda assets: assets[0].unlink(), id="missing"),
        pytest.param(lambda assets: assets[0].write_bytes(b""), id="empty"),
        pytest.param(
            lambda assets: (assets[0].parent / "unexpected.txt").write_text("extra"),
            id="extra",
        ),
        pytest.param(
            lambda assets: assets[-1].rename(
                assets[-1].with_name(assets[-1].name.replace("1.2.3", "1.2.4"))
            ),
            id="wrong-version",
        ),
        pytest.param(
            lambda assets: assets[-1].rename(
                assets[-1].parent / "hoimin-1.2.3-py3-none-manylinux2014_x86_64.whl"
            ),
            id="duplicate-platform",
        ),
    ],
)
def test_incomplete_or_mixed_assets_cannot_be_published(
    tmp_path: Path, damage_assets: Callable[[list[Path]], object]
) -> None:
    assets = release_assets(tmp_path)
    damage_assets(assets)

    observed_result = release(
        tmp_path,
        "checksums",
        "--directory",
        str(tmp_path),
        "--version",
        "1.2.3",
        "--commit",
        "a" * 40,
    )

    assert observed_result.returncode != 0
    assert not (tmp_path / "SHA256SUMS").exists()


def stage_publish_script_inputs(directory: Path) -> None:
    (directory / "tools").symlink_to(ROOT / "tools", target_is_directory=True)
    dist = directory / "dist"
    dist.mkdir()
    payload = dist / "payload.zip"
    payload.write_bytes(b"archive")
    manifest = f"{hashlib.sha256(payload.read_bytes()).hexdigest()}  {payload.name}\n"
    (dist / "SHA256SUMS").write_bytes(manifest.encode())
    (directory / "verified-release.SHA256SUMS").write_bytes(manifest.encode())
    listing = [
        [
            {"id": asset_id, "name": name, "state": "uploaded", "digest": digest}
            for asset_id, (name, digest) in enumerate(
                verified_digests(manifest.encode()).items(), 100
            )
        ]
    ]
    (directory / "fixture-asset-listing.json").write_text(json.dumps(listing))


def assert_manifest_receipt(directory: Path, *, succeeded: bool) -> None:
    output = directory / "release-outputs"
    if succeeded:
        manifest = (directory / "verified-release.SHA256SUMS").read_bytes()
        assert (
            output.read_text()
            == f"manifest-sha256={hashlib.sha256(manifest).hexdigest()}\n"
        )
    else:
        assert not output.exists()


@pytest.fixture
def publication(
    request: pytest.FixtureRequest, tmp_path: Path, mocker: MockerFixture
) -> tuple[subprocess.CompletedProcess[str], list[list[str]]]:
    assert isinstance(request.param, (str, dict))
    if isinstance(request.param, str):
        state, tag_status, identity = request.param, "current", {}
    elif request.param["mode"] == "publication-tag":
        state, tag_status, identity = (
            request.param["phase"],
            request.param["git_tag"],
            {},
        )
    else:
        state, tag_status, identity = "upload-identity", "current", request.param
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    (fake_bin / "python").symlink_to(sys.executable)
    gh = fake_bin / "gh"
    sleep = fake_bin / "sleep"
    sleep.write_text('#!/bin/sh\necho "$1" >> delays\n')
    sleep.chmod(0o755)
    gh.write_text(
        f"#!{sys.executable}\n"
        "import json, os, pathlib, sys\n"
        "args = sys.argv[1:]\n"
        "with pathlib.Path('calls.jsonl').open('a') as stream:\n"
        "    stream.write(json.dumps(args) + '\\n')\n"
        "state = os.environ['RELEASE_TEST_STATE']\n"
        "already_published = state.startswith('published')\n"
        "identity = json.loads(os.environ['RELEASE_TEST_IDENTITY'])\n"
        f"if args == {READ_TAG!r}:\n"
        "    tag_status = os.environ['RELEASE_TEST_GIT_TAG']\n"
        "    if tag_status == 'unavailable': sys.exit(1)\n"
        "    commit = os.environ['COMMIT'] if tag_status == 'current' else 'c' * 40\n"
        "    target = {'type': 'commit', 'sha': commit}\n"
        "    print(json.dumps({'ref': 'refs/tags/v1.2.3', 'object': target}))\n"
        "    sys.exit(0)\n"
        "def store_upload(destination):\n"
        "    if identity and destination not in identity['live']: sys.exit(1)\n"
        "    with pathlib.Path('upload-targets.jsonl').open('a') as out:\n"
        "        out.write(json.dumps(destination) + '\\n')\n"
        "    if destination == 42: pathlib.Path('uploaded').touch()\n"
        "if args[-1].endswith('/releases?per_page=100'):\n"
        "    row = {'id': 42, 'tag_name': 'v1.2.3'}\n"
        "    if state != 'missing-status': row['draft'] = not already_published\n"
        "    if state == 'inventory-unavailable':\n"
        "        print('[[]]')\n"
        "        sys.exit(1)\n"
        "    if state == 'no-pages': print('[]')\n"
        "    elif state == 'never-visible' or (state == 'delayed' "
        "and not pathlib.Path('delays').exists()):\n"
        "        print('[[]]')\n"
        "    elif state == 'missing' and not pathlib.Path('created').exists():\n"
        "        print('[[]]')\n"
        "    else: print(json.dumps([[row]]))\n"
        "elif args[:2] == ['release', 'create']:\n"
        "    pathlib.Path('created').touch()\n"
        "if args[:2] == ['release', 'upload']:\n"
        "    if state == 'upload-fails': sys.exit(1)\n"
        "    store_upload(identity.get('tag_target', 42))\n"
        "if args[:3] == ['api', '--method', 'POST']:\n"
        "    if state == 'upload-fails': sys.exit(1)\n"
        "    destination = int(args[3].split('/releases/')[1].split('/')[0])\n"
        "    store_upload(destination)\n"
        "if args[:3] == ['api', '--method', 'PATCH']:\n"
        "    pathlib.Path('patched').touch()\n"
        "if args == ['api', 'repos/owner/project/releases/42']:\n"
        "    draft = not already_published and not pathlib.Path('patched').exists()\n"
        "    retagged = state in ('retagged-before-patch', 'published-retagged')\n"
        "    tag = 'v1.2.4' if retagged else 'v1.2.3'\n"
        "    prerelease = state in ('draft-prerelease', 'published-prerelease')\n"
        "    listing = pathlib.Path('fixture-asset-listing.json').read_text()\n"
        "    assets, = json.loads(listing)\n"
        "    if state == 'changed-before-patch' or (not draft and "
        "state in ('published-stale-inventory', 'ack-stale-inventory')):\n"
        "        assets[0]['digest'] = 'sha256:' + '0' * 64\n"
        "    print(json.dumps({'id': 42, 'tag_name': tag, 'draft': draft, "
        "'prerelease': prerelease, 'assets': assets}))\n"
        "if args[:2] == ['api', '--paginate'] and args[-1].endswith('/assets'):\n"
        "    if state == 'ack-post-listing-fails' "
        "and pathlib.Path('patched').exists():\n"
        "        sys.exit(1)\n"
        "    if (already_published "
        "or state in ('retagged-before-patch', 'draft-prerelease') "
        "or state == 'changed-before-patch' "
        "or pathlib.Path('uploaded').exists()):\n"
        "        print(pathlib.Path('fixture-asset-listing.json').read_text())\n"
        "    else: print('[[]]')\n"
    )
    gh.chmod(0o755)
    mocker.patch.dict(
        os.environ, {"PATH": str(fake_bin) + os.pathsep + os.environ["PATH"]}
    )
    mocker.patch.dict(
        os.environ,
        {
            "RELEASE_TEST_STATE": state,
            "RELEASE_TEST_IDENTITY": json.dumps(identity),
            "RELEASE_TEST_GIT_TAG": tag_status,
            "TAG": "v1.2.3",
            "GH_REPO": "owner/project",
            "COMMIT": RELEASE_COMMIT,
            "GITHUB_OUTPUT": str(tmp_path / "release-outputs"),
        },
    )
    stage_publish_script_inputs(tmp_path)
    workflow = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())
    step = next(
        step
        for step in workflow["jobs"]["publish"]["steps"]
        if step.get("name") == "Publish complete release"
    )
    result = command("bash", "-e", "-o", "pipefail", "-c", step["run"], cwd=tmp_path)
    assert_manifest_receipt(tmp_path, succeeded=result.returncode == 0)
    calls: list[list[str]] = [
        json.loads(line) for line in (tmp_path / "calls.jsonl").read_text().splitlines()
    ]
    return result, calls


@pytest.mark.skipif(os.name != "posix", reason="GitHub publish job uses Ubuntu bash")
@pytest.mark.parametrize(
    ("publication", "visible"),
    [("delayed", True), ("never-visible", False)],
    indirect=["publication"],
)
def test_draft_visibility_retries_only_the_read(
    publication: tuple[subprocess.CompletedProcess[str], list[list[str]]],
    tmp_path: Path,
    *,
    visible: bool,
) -> None:
    result, calls = publication
    assert (result.returncode == 0) == visible, result.stderr
    assert sum(call[:2] == ["release", "create"] for call in calls) == 1
    delays = (tmp_path / "delays").read_text().splitlines()
    if visible:
        assert delays == ["1"]
        assert (tmp_path / "uploaded").exists()
    else:
        assert delays == ["1", "2", "4", "8", "16"]
        assert "still missing" in result.stderr
        assert not any(call[2:3] in (["POST"], ["PATCH"], ["DELETE"]) for call in calls)


@pytest.mark.skipif(os.name != "posix", reason="GitHub publish job uses Ubuntu bash")
@pytest.mark.parametrize("publication", ["published"], indirect=True)
def test_published_release_preserves_assets(
    publication: tuple[subprocess.CompletedProcess[str], list[list[str]]],
) -> None:
    result, calls = publication

    assert result.returncode == 0, result.stderr
    assert calls == [
        ["api", "--paginate", "--slurp", "repos/owner/project/releases?per_page=100"],
        ["api", "repos/owner/project/releases/42"],
        ["api", "--paginate", "--slurp", "repos/owner/project/releases/42/assets"],
        READ_TAG,
    ]


@pytest.mark.skipif(os.name != "posix", reason="GitHub publish job uses Ubuntu bash")
@pytest.mark.parametrize("publication", ["published-retagged"], indirect=True)
def test_retagged_published_release_fails_on_rerun(
    publication: tuple[subprocess.CompletedProcess[str], list[list[str]]],
) -> None:
    result, calls = publication

    assert result.returncode != 0
    assert calls == [
        ["api", "--paginate", "--slurp", "repos/owner/project/releases?per_page=100"],
        ["api", "repos/owner/project/releases/42"],
    ]


@pytest.mark.skipif(os.name != "posix", reason="GitHub publish job uses Ubuntu bash")
@pytest.mark.parametrize(
    "publication", ["published-stale-inventory", "ack-stale-inventory"], indirect=True
)
def test_published_response_must_match_the_verified_manifest(
    publication: tuple[subprocess.CompletedProcess[str], list[list[str]]],
    tmp_path: Path,
) -> None:
    result, calls = publication

    assert result.returncode != 0, result.stdout
    assert calls[-1] == ["api", "repos/owner/project/releases/42"]
    assert_manifest_receipt(tmp_path, succeeded=False)


@pytest.mark.skipif(os.name != "posix", reason="GitHub publish job uses Ubuntu bash")
@pytest.mark.parametrize(
    "publication", ["draft-prerelease", "published-prerelease"], indirect=True
)
def test_stable_release_workflow_rejects_prerelease(
    publication: tuple[subprocess.CompletedProcess[str], list[list[str]]],
) -> None:
    result, calls = publication

    assert result.returncode != 0
    assert calls[-1] == ["api", "repos/owner/project/releases/42"]
    assert not any(args[:2] == ["api", "--method"] for args in calls)


@pytest.mark.skipif(os.name != "posix", reason="GitHub publish job uses Ubuntu bash")
@pytest.mark.parametrize("publication", ["missing-status"], indirect=True)
def test_unrecognized_release_status_stops_before_upload(
    publication: tuple[subprocess.CompletedProcess[str], list[list[str]]],
) -> None:
    result, calls = publication
    assert result.returncode != 0
    assert [args[:2] for args in calls] == [["api", "--paginate"]]


@pytest.mark.skipif(os.name != "posix", reason="GitHub publish job uses Ubuntu bash")
@pytest.mark.parametrize(
    "publication", ["inventory-unavailable", "no-pages"], indirect=True
)
def test_invalid_release_inventory_stops_before_create(
    publication: tuple[subprocess.CompletedProcess[str], list[list[str]]],
) -> None:
    result, calls = publication
    assert result.returncode != 0
    assert [args[:2] for args in calls] == [["api", "--paginate"]]


@pytest.mark.skipif(os.name != "posix", reason="GitHub publish job uses Ubuntu bash")
@pytest.mark.parametrize("publication", ["upload-fails"], indirect=True)
def test_failed_upload_leaves_release_unpublished(
    publication: tuple[subprocess.CompletedProcess[str], list[list[str]]],
) -> None:
    result, calls = publication

    assert result.returncode != 0
    writes = sent_release_writes(calls)
    assert writes == [(4, "POST"), (7, "POST")]
    draft = ["api", "repos/owner/project/releases/42"]
    for index, _ in writes:
        assert calls[index - 2 : index] == [draft, READ_TAG]
    assert calls[-1] == [
        "api",
        "--paginate",
        "--slurp",
        "repos/owner/project/releases/42/assets",
    ]


@pytest.mark.skipif(os.name != "posix", reason="GitHub publish job uses Ubuntu bash")
@pytest.mark.parametrize("publication", ["ack-post-listing-fails"], indirect=True)
def test_acknowledged_patch_still_requires_published_asset_listing(
    publication: tuple[subprocess.CompletedProcess[str], list[list[str]]],
) -> None:
    result, calls = publication

    assert result.returncode != 0
    assert calls[-2:] == [
        ["api", "repos/owner/project/releases/42"],
        ["api", "--paginate", "--slurp", "repos/owner/project/releases/42/assets"],
    ]


@pytest.mark.skipif(os.name != "posix", reason="GitHub publish job uses Ubuntu bash")
@pytest.mark.parametrize("publication", ["retagged-before-patch"], indirect=True)
def test_retagged_draft_cannot_be_published(
    publication: tuple[subprocess.CompletedProcess[str], list[list[str]]],
) -> None:
    result, calls = publication
    assert result.returncode != 0
    assert not any(args[:2] == ["api", "--method"] for args in calls)


@pytest.mark.skipif(os.name != "posix", reason="GitHub publish job uses Ubuntu bash")
@pytest.mark.parametrize("publication", ["changed-before-patch"], indirect=True)
def test_draft_asset_change_visible_in_final_read_blocks_publish(
    publication: tuple[subprocess.CompletedProcess[str], list[list[str]]],
) -> None:
    result, calls = publication

    assert not any(args[:2] == ["api", "--method"] for args in calls)
    assert result.returncode != 0
    assert calls[-1] == ["api", "repos/owner/project/releases/42"]


def publication_cases(mode: str = "internal-fixture") -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/github-release-publication.jsonl"
    rows = map(json.loads, corpus.read_text(encoding="utf-8").splitlines())
    return [pytest.param(row, id=row["id"]) for row in rows if row["mode"] == mode]


def stage_publication_gh(directory: Path, fixture: str) -> dict[str, str]:
    fake_bin = directory / "bin"
    fake_bin.mkdir()
    (fake_bin / "python").symlink_to(sys.executable)
    gh = fake_bin / "gh"
    launcher = shlex.join([sys.executable, str(ROOT / "tests" / fixture)])
    gh.write_text(f'#!/bin/bash\nexec {launcher} "$@"\n')
    gh.chmod(0o755)
    return {
        "PATH": str(fake_bin) + os.pathsep + os.environ["PATH"],
        "TAG": "v1.2.3",
        "GH_REPO": "owner/project",
        "COMMIT": RELEASE_COMMIT,
        "GITHUB_OUTPUT": str(directory / "release-outputs"),
    }


def sent_release_writes(calls: list[list[str]]) -> list[tuple[int, str]]:
    return [
        (index, call[2])
        for index, call in enumerate(calls)
        if call[:2] == ["api", "--method"] and call[2] in {"DELETE", "POST", "PATCH"}
    ]


@pytest.mark.skipif(os.name != "posix", reason="GitHub publish job uses Ubuntu bash")
@pytest.mark.parametrize(
    "publication", publication_cases("publication-tag"), indirect=True
)
def test_release_tag_gate_at_creation_and_published_retry(
    publication: tuple[subprocess.CompletedProcess[str], list[list[str]]],
    request: pytest.FixtureRequest,
) -> None:
    case = request.node.callspec.params["publication"]
    result, calls = publication
    assert (result.returncode == 0) == case["succeeded"], result.stderr
    assert any(call[:2] == ["release", "create"] for call in calls) == case["create"]
    assert not sent_release_writes(calls)
    assert calls[-1] == READ_TAG


@pytest.mark.skipif(os.name != "posix", reason="GitHub publish job uses Ubuntu bash")
@pytest.mark.parametrize("case", publication_cases("draft-write-guard"))
def test_release_draft_guard_matches_lean(tmp_path: Path, case: dict[str, Any]) -> None:
    result, calls = run_draft_guard_replay(tmp_path, case)
    writes = sent_release_writes(calls)
    assert result.returncode == (0 if case["succeeded"] else 1), result.stderr
    assert [method for _, method in writes] == case["expected"]
    draft_read = ["api", "repos/owner/project/releases/42"]
    assert calls.count(READ_TAG) == case["tag_reads"]
    for index, _ in writes:
        tag_read = (
            [READ_TAG, READ_ANNOTATION]
            if calls[index - 1] == READ_ANNOTATION
            else [READ_TAG]
        )
        origin = [draft_read, *tag_read]
        assert calls[index - len(origin) : index] == origin
    assert calls.count(draft_read) == len(writes) + 1


def run_draft_guard_replay(
    tmp_path: Path, case: dict[str, Any]
) -> tuple[subprocess.CompletedProcess[str], list[list[str]]]:
    stage_publish_script_inputs(tmp_path)
    environment = stage_publication_gh(
        tmp_path, "github_release_draft_guard_fixture.py"
    )
    (tmp_path / "draft-guard-case.json").write_text(json.dumps(case))
    log = tmp_path / "calls.jsonl"
    log.write_text("")
    _, script = publication_steps()
    with patch.dict(os.environ, environment):
        result = command("bash", "-e", "-o", "pipefail", "-c", script, cwd=tmp_path)

    assert_manifest_receipt(tmp_path, succeeded=result.returncode == 0)
    return result, [json.loads(line) for line in log.read_text().splitlines()]


@pytest.mark.skipif(os.name != "posix", reason="GitHub publish job uses Ubuntu bash")
@pytest.mark.parametrize("case", publication_cases("replacement-guard"))
def test_rechecked_asset_replacement_matches_lean(
    tmp_path: Path, case: dict[str, Any]
) -> None:
    result, calls = run_draft_guard_replay(tmp_path, case)

    writes = [method for _, method in sent_release_writes(calls)]
    assert writes == case["expected"]
    assert result.returncode == (0 if case["succeeded"] else 1), result.stderr
    if not case["succeeded"]:
        assert calls[-1] == ["api", "repos/owner/project/releases/42"]


@pytest.mark.skipif(os.name != "posix", reason="GitHub publish job uses Ubuntu bash")
@pytest.mark.parametrize("case", publication_cases("deletion-recovery"))
def test_release_delete_recovery_matches_lean(
    tmp_path: Path, case: dict[str, Any]
) -> None:
    result, calls = run_draft_guard_replay(tmp_path, case)

    writes = sent_release_writes(calls)
    assert [method for _, method in writes] == case["expected"]
    assert result.returncode == (0 if case["succeeded"] else 1), result.stderr
    (delete_index, _), *later = writes
    read = ["api", "repos/owner/project/releases/42"]
    assert calls[delete_index + 1] == read
    for index, method in later:
        if method == "POST":
            assert calls[delete_index + 1 : index] == [read, READ_TAG, read, READ_TAG]


@pytest.mark.skipif(os.name != "posix", reason="GitHub publish job uses Ubuntu bash")
@pytest.mark.parametrize(
    "publication", publication_cases("upload-identity"), indirect=True
)
def test_release_asset_upload_target_matches_lean(
    publication: tuple[subprocess.CompletedProcess[str], list[list[str]]],
    request: pytest.FixtureRequest,
    tmp_path: Path,
) -> None:
    case = request.node.callspec.params["publication"]
    result, calls = publication
    uploads = [args for args in calls if args[:3] == ["api", "--method", "POST"]]
    assert uploads
    assert all(
        args[3].startswith(
            f"https://uploads.github.com/repos/owner/project/releases/{case['selected']}/assets?name="
        )
        for args in uploads
    )
    writes = tmp_path / "upload-targets.jsonl"
    if case["expected"] is None:
        assert not writes.exists()
        assert result.returncode != 0
        assert not any(args[:3] == ["api", "--method", "PATCH"] for args in calls)
    else:
        assert {json.loads(line) for line in writes.read_text().splitlines()} == {
            case["expected"]
        }
        assert result.returncode == 0, result.stderr


def publication_steps() -> tuple[list[str], str]:
    workflow = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())
    verify, publish = workflow["jobs"]["publish"]["steps"][-2:]
    assert verify["name"] == "Verify unchanged release assets"
    assert verify["env"] == {
        "VERSION": "${{ needs.prepare.outputs.version }}",
        "COMMIT": "${{ needs.prepare.outputs.commit }}",
        "VALIDATED_MANIFEST_SHA256": "${{ needs.validate.outputs.manifest-sha256 }}",
    }
    args = shlex.split(verify["run"])
    assert args[:6] == [
        "uv",
        "run",
        "--frozen",
        "--no-sync",
        "python",
        "tools/release.py",
    ]
    inputs = {"$VERSION": "1.2.3", "$COMMIT": "a" * 40}
    assert args[-6:] == [
        "--verify",
        "--expected-manifest-sha256",
        "$VALIDATED_MANIFEST_SHA256",
        "--print-manifest",
        ">",
        "verified-release.SHA256SUMS",
    ]
    verification_args = [inputs.get(argument, argument) for argument in args[6:-2]]
    assert publish["name"] == "Publish complete release"
    assert "if" not in publish
    assert publish["env"]["COMMIT"] == verify["env"]["COMMIT"]
    script = publish["run"]
    assert isinstance(script, str)
    return verification_args, script


@pytest.mark.parametrize(
    "page",
    [
        pytest.param([], id="missing-asset"),
        pytest.param(
            [{"id": 1, "name": "archive.zip", "state": "uploaded"}], id="missing-digest"
        ),
        pytest.param(
            [
                {
                    "id": 1,
                    "name": "archive.zip",
                    "state": "starter",
                    "digest": "sha256:fixture",
                }
            ],
            id="incomplete-upload",
        ),
    ],
)
def test_draft_asset_check_requires_a_complete_digest(page: object) -> None:
    assert not release_matches_verified_assets(
        {"archive.zip": "sha256:fixture"}, [page]
    )


@pytest.mark.parametrize(
    "identity",
    [
        pytest.param({}, id="missing"),
        pytest.param({"id": None}, id="null"),
        pytest.param({"id": True}, id="boolean"),
        pytest.param({"id": 0}, id="zero"),
        pytest.param({"id": -1}, id="negative"),
        pytest.param({"id": 1.0}, id="float"),
        pytest.param({"id": "1"}, id="string"),
    ],
)
def test_release_asset_verification_requires_a_positive_integer_id(
    identity: dict[str, object],
) -> None:
    expected = {"archive.zip": "sha256:fixture"}
    asset = {
        "name": "archive.zip",
        "state": "uploaded",
        "digest": expected["archive.zip"],
    }

    assert release_matches_verified_assets(expected, [[{**asset, "id": 1}]])
    assert not release_matches_verified_assets(expected, [[{**asset, **identity}]])


def test_release_asset_verification_checks_ids_of_unrelated_rows() -> None:
    expected = {"archive.zip": "sha256:fixture"}
    asset = {
        "id": 1,
        "name": "archive.zip",
        "state": "uploaded",
        "digest": expected["archive.zip"],
    }
    unrelated = {"id": 2, "name": "older-file.zip", "state": "uploaded"}

    assert release_matches_verified_assets(expected, [[asset], [unrelated]])
    assert not release_matches_verified_assets(
        expected, [[asset], [{**unrelated, "id": 1}]]
    )


@pytest.mark.skipif(os.name != "posix", reason="GitHub publish job uses Ubuntu bash")
@pytest.mark.parametrize("case", publication_cases())
def test_publish_script_matches_draft_publication_model(
    tmp_path: Path, case: dict[str, Any]
) -> None:
    assert case["schema"] == 1
    assert case["mode"] == "internal-fixture"
    environment = stage_publication_gh(tmp_path, "github_release_gh_fixture.py")

    server = tmp_path / "server.json"
    server.write_text(json.dumps(case["initial"]))
    dist = tmp_path / "dist"
    dist.mkdir()
    all_assets = release_assets(dist)
    attach_sboms(all_assets)

    verification_args, script = publication_steps()
    generated = release(
        tmp_path, *verification_args[: verification_args.index("--verify")]
    )
    assert generated.returncode == 0, generated.stderr
    manifest_sha256 = hashlib.sha256((dist / "SHA256SUMS").read_bytes()).hexdigest()
    verification_args = [
        manifest_sha256 if argument == "$VALIDATED_MANIFEST_SHA256" else argument
        for argument in verification_args
    ]
    # The model projects two standalone archives and the manifest.
    tracked = [*all_assets[:2], dist / "SHA256SUMS"]
    (tmp_path / "tracked-assets.txt").write_text(
        "\n".join(path.name for path in tracked)
    )
    original = [path.read_bytes() for path in tracked]
    (tmp_path / "tools").symlink_to(ROOT / "tools", target_is_directory=True)
    observations = case["expected"]
    log = tmp_path / "calls.jsonl"
    for job, expected in zip(case["jobs"], observations, strict=True):
        (tmp_path / "release-outputs").unlink(missing_ok=True)
        for path, prior in zip(tracked, original, strict=True):
            path.write_bytes(prior)
        verified = release(tmp_path, *verification_args)
        assert verified.returncode == 0, verified.stderr
        content = verified.stdout.encode()
        assert content == (dist / "SHA256SUMS").read_bytes()
        (tmp_path / "verified-release.SHA256SUMS").write_bytes(content)
        (tmp_path / "verified-digests.json").write_text(
            json.dumps(verified_digests(content))
        )
        for index in job["changed_assets"]:
            tracked[index].write_bytes(original[index] + b"changed after verification")
        if job["unverified_local_asset"]:
            (dist / "unverified.zip").write_bytes(b"not in the verified inventory")
        log.write_text("")
        (tmp_path / "job.json").write_text(json.dumps(job))
        with patch.dict(os.environ, environment):
            result = command("bash", "-e", "-o", "pipefail", "-c", script, cwd=tmp_path)
        assert (result.returncode == 0) == expected["succeeded"], result.stderr
        assert_manifest_receipt(tmp_path, succeeded=expected["succeeded"])
        assert json.loads(server.read_text()) == expected["release"]
        assert [json.loads(line) for line in log.read_text().splitlines()] == expected[
            "calls"
        ]
        if job["changed_assets"]:
            recheck = release(tmp_path, *verification_args)
            assert recheck.returncode != 0
            assert recheck.stdout == ""
            assert (
                "SBOM metadata/artifact mismatch" in recheck.stderr
                or "SHA256SUMS does not match" in recheck.stderr
            )


@pytest.mark.skipif(os.name != "posix", reason="GitHub publish job uses Ubuntu bash")
@pytest.mark.parametrize(
    ("publication", "expected_operations", "expected_create_flags"),
    [
        (
            "missing",
            [
                "api",
                "verify-tag",
                "create",
                "api",
                "api",
                "api",
                "verify-tag",
                "upload",
                "api",
                "verify-tag",
                "upload",
                "api",
                "api",
                "verify-tag",
                "api",
                "api",
                "api",
                "verify-tag",
            ],
            [(True, True)],
        ),
        (
            "draft",
            [
                "api",
                "api",
                "api",
                "verify-tag",
                "upload",
                "api",
                "verify-tag",
                "upload",
                "api",
                "api",
                "verify-tag",
                "api",
                "api",
                "api",
                "verify-tag",
            ],
            [],
        ),
    ],
    indirect=["publication"],
)
def test_publishing_resumes_drafts(
    publication: tuple[subprocess.CompletedProcess[str], list[list[str]]],
    expected_operations: list[str],
    expected_create_flags: list[tuple[bool, bool]],
) -> None:
    result, calls = publication
    operations = [
        "upload"
        if args[:3] == ["api", "--method", "POST"]
        else "create"
        if args[:2] == ["release", "create"]
        else "verify-tag"
        if args == READ_TAG
        else "api"
        for args in calls
    ]

    assert result.returncode == 0, result.stderr
    assert operations == expected_operations
    assert calls[-4] == [
        "api",
        "--method",
        "PATCH",
        "repos/owner/project/releases/42",
        "-F",
        "draft=false",
        "-f",
        "make_latest=legacy",
    ]
    assert [
        ("--draft" in args, "--verify-tag" in args)
        for args in calls
        if args[:2] == ["release", "create"]
    ] == expected_create_flags


@pytest.mark.skipif(os.name != "posix", reason="GitHub publish job uses Ubuntu bash")
@pytest.mark.parametrize("order", [("v1.2.3", "v1.2.4"), ("v1.2.4", "v1.2.3")])
def test_publication_uses_server_version_selection_in_both_finish_orders(
    tmp_path: Path, mocker: MockerFixture, order: tuple[str, str]
) -> None:
    # This double models the documented API contract, not GitHub internals.
    # Its default promotes the last publisher; legacy selects by version.
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    (fake_bin / "python").symlink_to(sys.executable)
    gh = fake_bin / "gh"
    gh.write_text(
        f"#!{sys.executable}\n"
        "import json, os, pathlib, sys\n"
        "args = sys.argv[1:]\n"
        "tag = os.environ['TAG']\n"
        "tag_endpoint = f'repos/owner/project/git/ref/tags/{tag}'\n"
        "path = pathlib.Path('server.json')\n"
        "state = json.loads(path.read_text())\n"
        "if args[-1].endswith('/releases?per_page=100'):\n"
        "    row = {'id': int(tag.rsplit('.', 1)[1]), 'tag_name': tag,\n"
        "           'draft': tag not in state['published'], 'prerelease': False}\n"
        "    print(json.dumps([[row]]))\n"
        "elif args[:2] == ['api', '--paginate']:\n"
        "    print(pathlib.Path('fixture-asset-listing.json').read_text())\n"
        "elif args == ['api', '--method', 'GET', tag_endpoint]:\n"
        "    target = {'type': 'commit', 'sha': os.environ['COMMIT']}\n"
        "    print(json.dumps({'ref': f'refs/tags/{tag}', 'object': target}))\n"
        "elif args[:2] == ['api', '--method']:\n"
        "    state['published'].append(tag)\n"
        "    if 'make_latest=legacy' in args:\n"
        "        state['latest'] = max(state['published'],\n"
        "            key=lambda v: tuple(map(int, v[1:].split('.'))))\n"
        "    else: state['latest'] = tag\n"
        "    path.write_text(json.dumps(state))\n"
        "elif len(args) == 2 and args[0] == 'api':\n"
        "    row = {'id': int(tag.rsplit('.', 1)[1]), 'tag_name': tag,\n"
        "           'draft': tag not in state['published'], 'prerelease': False}\n"
        "    listing = pathlib.Path('fixture-asset-listing.json').read_text()\n"
        "    row['assets'], = json.loads(listing)\n"
        "    print(json.dumps(row))\n"
    )
    gh.chmod(0o755)
    mocker.patch.dict(
        os.environ, {"PATH": str(fake_bin) + os.pathsep + os.environ["PATH"]}
    )
    mocker.patch.dict(
        os.environ,
        {
            "GH_REPO": "owner/project",
            "COMMIT": RELEASE_COMMIT,
            "GITHUB_OUTPUT": str(tmp_path / "release-outputs"),
        },
    )
    (tmp_path / "server.json").write_text('{"published": [], "latest": null}')
    stage_publish_script_inputs(tmp_path)
    workflow = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())
    step = next(
        step
        for step in workflow["jobs"]["publish"]["steps"]
        if step.get("name") == "Publish complete release"
    )
    first_tag, second_tag = order

    mocker.patch.dict(os.environ, {"TAG": first_tag})
    first = command("bash", "-e", "-o", "pipefail", "-c", step["run"], cwd=tmp_path)
    mocker.patch.dict(os.environ, {"TAG": second_tag})
    second = command("bash", "-e", "-o", "pipefail", "-c", step["run"], cwd=tmp_path)
    state = json.loads((tmp_path / "server.json").read_text())

    assert (first.returncode, second.returncode) == (0, 0), (
        first.stderr,
        second.stderr,
    )
    assert state["published"] == list(order)
    assert state["latest"] == "v1.2.4"


def test_release_lock_bytes_match_with_windows_default_newlines(
    repository: Path,
    mocker: MockerFixture,
) -> None:
    original_write_text_spec = Path.write_text
    original = Path.write_text

    def windows_write(
        path: Path,
        data: str,
        *,
        encoding: str | None = None,
        errors: str | None = None,
        newline: str | None = None,
    ) -> int:
        # Reproduce TextIOWrapper's Windows default on any test host.
        return original(
            path,
            data,
            encoding=encoding,
            errors=errors,
            newline={None: "\r\n"}.get(newline, newline),
        )

    mocker.patch.object(
        Path,
        "write_text",
        create_autospec(original_write_text_spec, side_effect=windows_write),
    )

    automation.set_version(repository, "1.2.3")
    lock = (repository / "Cargo.lock").read_bytes()

    assert b'version = "1.2.3"' in lock
    assert b"\r\n" not in lock


def test_package_rejects_unknown_platform_before_creating_output(
    tmp_path: Path,
) -> None:
    output = tmp_path / "dist"
    with pytest.raises(ValueError, match="unsupported platform"):
        automation.package(
            tmp_path, tmp_path / "missing", "unsupported", "1.2.3", output
        )
    assert not output.exists()


def test_package_rejects_empty_binary_before_creating_output(tmp_path: Path) -> None:
    binary = tmp_path / "hoimin"
    binary.touch()
    output = tmp_path / "dist"
    with pytest.raises(ValueError, match="empty executable"):
        automation.package(tmp_path, binary, "linux-x86_64", "1.2.3", output)
    assert not output.exists()


def test_checksums_rejects_inconsistent_sbom_lock_digests(tmp_path: Path) -> None:
    assets = release_assets(tmp_path)
    documents = attach_sboms(assets)
    document = documents[0]
    data = json.loads(document.read_text(encoding="utf-8"))
    lock_digest = next(
        prop
        for prop in data["metadata"]["properties"]
        if prop["name"] == "hoimin:lock:sha256"
    )
    lock_digest["value"] = "f" * 64
    document.write_text(json.dumps(data), encoding="utf-8")
    with pytest.raises(ValueError, match=r"different Cargo\.lock files"):
        automation.checksums(tmp_path, "1.2.3", "a" * 40)
    assert not (tmp_path / "SHA256SUMS").exists()


def test_checksums_rejects_empty_asset_with_matching_sbom(tmp_path: Path) -> None:
    assets = release_assets(tmp_path)
    assets[0].write_bytes(b"")
    attach_sboms(assets)
    with pytest.raises(ValueError, match="empty or non-file release asset"):
        automation.checksums(tmp_path, "1.2.3", "a" * 40)
    assert not (tmp_path / "SHA256SUMS").exists()


@pytest.mark.parametrize("commit", ["abc", "A" * 40])
def test_reservation_rejects_noncanonical_sha_before_git(
    tmp_path: Path, commit: str
) -> None:
    with pytest.raises(ValueError, match="full commit SHA"):
        automation.reserve_tag(tmp_path, commit)


def test_exhausted_reservation_recovers_remote_tag(
    repository: Path, mocker: MockerFixture
) -> None:
    commit = git(repository, "rev-parse", "HEAD")
    git(repository, "tag", "v1.2.3")
    git(repository, "push", "origin", "--tags")
    mocker.patch.object(automation, "TAG_ATTEMPTS", 0)
    assert automation.reserve_tag(repository, commit) == "v1.2.3"


def test_packaging_copies_built_wheels(tmp_path: Path) -> None:
    wheels = tmp_path / "target/wheels"
    wheels.mkdir(parents=True)
    wheel = wheels / "hoimin.whl"
    wheel.write_bytes(b"wheel payload")
    _, _, result = package_inputs(tmp_path, "linux-x86_64", "hoimin")
    assert result.returncode == 0, result.stderr
    assert (tmp_path / "dist" / wheel.name).read_bytes() == wheel.read_bytes()
