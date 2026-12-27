from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
from pathlib import Path
from unittest.mock import create_autospec

import pytest
from pytest_mock import MockerFixture

from tools import ci_selection


@pytest.mark.parametrize(
    ("path", "expected"),
    [
        ("formal/quint/budget.qnt", {"quint", "connect"}),
        ("formal/quint/report_archive_profile.qnt", {"quint", "connect"}),
        ("formal/quint/analysis_spool.qnt", {"quint"}),
        ("formal/quint/report_export.qnt", {"quint", "lean"}),
        ("formal/quint/package-lock.json", {"quint", "connect", "lean"}),
        ("formal/quint/traces/workers_0.itf.json", {"quint", "replay", "lean"}),
        ("formal/quint/connect/Cargo.lock", {"connect"}),
        ("vendor/itf/src/lib.rs", {"connect"}),
        ("tools/verify_quint.py", {"quint", "lean"}),
        ("tools/verify_quint_connect.py", {"connect"}),
        ("formal/HoiminOracle/HoiminOracle/Cli/Main.lean", {"lean"}),
        (
            "formal/HoiminOracle/tools/lean_resource_guard.py",
            {"quint", "connect", "lean"},
        ),
        ("crates/hoimin-core/src/budget_projection.rs", {"connect", "replay"}),
        ("crates/hoimin-cli/src/progress/mod.rs", {"connect"}),
        ("crates/hoimin-cli/src/session/mod.rs", {"replay"}),
        ("crates/hoimin-cli/tests/golden/events/schema-v10-current.jsonl", {"connect"}),
        ("crates/hoimin-core/tests/support/workers_model.rs", {"connect", "replay"}),
        ("crates/hoimin-cli/src/telemetry.rs", set()),
        ("tests/test_example.py", set()),
        ("tools/release.py", set()),
    ],
)
def test_formal_checks_follow_their_inputs(path: str, expected: set[str]) -> None:
    flags = ci_selection.classify([path])
    assert {
        name for name in ("quint", "connect", "replay", "lean") if flags[name]
    } == expected


def test_schedule_runs_formal_checks_without_building_packages() -> None:
    flags = ci_selection.plan(Path.cwd(), "schedule", {})
    selected = ci_selection.selected_jobs(flags)
    assert {name for name, required in selected.items() if required} == {
        "quality",
        "workflow-lint",
        "quint",
        "quint-connect",
        "quint-replay",
        "lean-audit",
        "boundary-contracts",
    }


@pytest.mark.parametrize(
    "path",
    [
        "tools/docs_site.py",
        "tests/test_docs_site.py",
        "mkdocs.yml",
        ".github/workflows/documentation.yml",
    ],
)
def test_documentation_inputs_use_the_dedicated_build(path: str) -> None:
    flags = ci_selection.classify([path])

    assert flags == dict.fromkeys(ci_selection.CATEGORIES, False)


@pytest.mark.parametrize(
    ("path", "expected"),
    [
        ("README.md", {"distribution"}),
        ("CONTRIBUTING.md", set()),
        ("docs/user/guides/usage.md", set()),
        ("docs/user/reference/cli.md", {"rust"}),
        ("docs/development/work/audits/note.md", set()),
        ("crates/hoimin-cli/src/main.rs", {"rust", "python", "boundary"}),
        (
            "crates/hoimin-cli/src/session/mod.rs",
            {"rust", "python", "boundary", "replay"},
        ),
        ("vendor/ruff_python_parser/src/lib.rs", {"rust", "python", "boundary"}),
        ("tests/test_example.py", {"python"}),
        (
            "formal/HoiminOracle/HoiminOracle/Cli/Main.lean",
            {"lean", "rust", "boundary"},
        ),
        ("formal/quint/counterexamples/bad.itf.json", {"quint", "lean"}),
        ("tools/verify_quint.py", {"python", "quint", "lean"}),
        ("tools/verify_quint_connect.py", {"python", "connect"}),
        ("tools/release.py", {"python", "distribution"}),
        ("tools/release_draft.py", {"python", "distribution"}),
        ("tools/release_file.py", {"python", "distribution"}),
        ("tests/wheel_smoke.py", {"python", "distribution"}),
        ("LICENSE", {"distribution"}),
        (
            "docs/user/reference/json-schema/report.json",
            {"rust", "python", "boundary", "distribution"},
        ),
        ("docs/development/work/audits/repro.py", set(ci_selection.CATEGORIES)),
        ("tests/fixtures/case.json", {"rust", "python", "boundary"}),
        (".github/workflows/ci.yml", set(ci_selection.CATEGORIES) - {"distribution"}),
        (".github/workflows/non-linux-ci.yml", {"python", "rust"}),
        (".github/workflows/dependency-audit.yml", {"python"}),
        ("skills/hoimin-mutation-testing/SKILL.md", {"python"}),
        (".github/workflows/release.yml", {"python", "distribution"}),
        (
            "Cargo.lock",
            {"python", "rust", "distribution", "connect", "replay", "boundary"},
        ),
        (
            "rust-toolchain.toml",
            {"python", "rust", "distribution", "connect", "replay", "boundary"},
        ),
        ("uv.lock", {"python", "rust", "distribution", "boundary"}),
        ("unknown-file", set(ci_selection.CATEGORIES)),
    ],
)
def test_classification_keeps_executable_inputs_out_of_documentation(
    path: str, expected: set[str]
) -> None:
    flags = ci_selection.classify([path])

    assert {key for key, value in flags.items() if value} == expected


def test_mixed_changes_union_their_requirements() -> None:
    paths = ["LICENSE", "tests/test_example.py", "formal/quint/connect/Cargo.lock"]

    flags = ci_selection.classify(paths)

    assert {key for key, selected in flags.items() if selected} == {
        "python",
        "connect",
        "distribution",
    }


def test_empty_diff_requires_no_checks() -> None:
    flags = ci_selection.classify([])

    assert not any(flags.values())


def git(root: Path, *args: str) -> str:
    executable = shutil.which("git")
    assert executable is not None
    return subprocess.check_output(  # noqa: S603
        [executable, "-C", str(root), *args], text=True
    ).strip()


def test_diff_includes_deleted_and_both_renamed_paths(tmp_path: Path) -> None:
    git(tmp_path, "init")
    git(tmp_path, "config", "user.name", "CI test")
    git(tmp_path, "config", "user.email", "ci@example.invalid")
    (tmp_path / "executable.py").write_text("print(1)\n")
    git(tmp_path, "add", ".")
    git(tmp_path, "commit", "-m", "base")
    base = git(tmp_path, "rev-parse", "HEAD")
    (tmp_path / "executable.py").rename(tmp_path / "README.md")
    git(tmp_path, "add", "-A")
    git(tmp_path, "commit", "-m", "rename")

    paths = ci_selection.changed_paths(tmp_path, base, "HEAD", merge_base=False)

    classification = ci_selection.classify(paths)

    assert set(paths) == {"executable.py", "README.md"}
    assert all(classification.values())


def test_missing_git_revision_falls_back_to_all_checks(tmp_path: Path) -> None:
    flags = ci_selection.plan(
        tmp_path,
        "pull_request",
        {"pull_request": {"base": {"sha": "missing"}, "head": {"sha": "missing"}}},
    )

    assert all(flags.values())


@pytest.mark.parametrize(
    "event", ["workflow_dispatch", "pull_request_target", "unknown"]
)
def test_events_without_a_trustworthy_diff_select_everything(event: str) -> None:
    flags = ci_selection.plan(Path.cwd(), event, {})

    assert all(flags.values())


def needs_for(flags: dict[str, bool]) -> dict[str, dict[str, object]]:
    needs: dict[str, dict[str, object]] = {
        "changes": {
            "result": "success",
            "outputs": {key: str(value).lower() for key, value in flags.items()},
        }
    }
    needs.update(
        {
            job: {"result": "success" if required else "skipped"}
            for job, required in ci_selection.selected_jobs(flags).items()
        }
    )
    return needs


def test_aggregate_accepts_only_intentional_skips() -> None:
    needs = needs_for(ci_selection.classify(["docs/user/guides/usage.md"]))

    errors = ci_selection.aggregate(needs)

    assert errors == []


@pytest.mark.parametrize("result", ["failure", "cancelled", "skipped", "neutral", ""])
@pytest.mark.parametrize(
    "job",
    [
        "changes",
        "quality",
        "workflow-lint",
        "rust",
        "lean-audit",
        "quint",
        "quint-connect",
        "quint-replay",
        "boundary-contracts",
    ],
)
def test_required_job_never_becomes_success(result: str, job: str) -> None:
    needs = needs_for(dict.fromkeys(ci_selection.CATEGORIES, True))
    needs[job]["result"] = result

    errors = ci_selection.aggregate(needs)

    assert errors


@pytest.mark.parametrize("value", [None, "", "True", "garbage"])
def test_missing_or_invalid_planner_output_fails_closed(value: object) -> None:
    needs = needs_for(ci_selection.classify(["README.md"]))
    needs["changes"]["outputs"] = {"rust": value}

    errors = ci_selection.aggregate(needs)

    assert errors


def test_missing_required_job_is_rejected() -> None:
    needs = needs_for(dict.fromkeys(ci_selection.CATEGORIES, True))
    del needs["rust"]

    errors = ci_selection.aggregate(needs)

    assert errors


def test_unexpected_failure_is_rejected() -> None:
    needs = needs_for(ci_selection.classify(["README.md"]))
    needs["rust"]["result"] = "failure"

    errors = ci_selection.aggregate(needs)

    assert errors


def test_aggregate_cli_propagates_failure() -> None:
    needs = needs_for(dict.fromkeys(ci_selection.CATEGORIES, True))
    needs["rust"]["result"] = "cancelled"

    result = subprocess.run(
        [sys.executable, "-m", "tools.ci_selection", "aggregate"],
        input=json.dumps(needs),
        capture_output=True,
        text=True,
        check=False,
    )

    assert result.returncode == 1
    assert "rust" in result.stdout


@pytest.mark.parametrize(
    ("event", "expected"),
    [("pull_request", False), ("merge_group", True), ("push", True)],
    ids=["pr-excludes-base-only-changes", "merge-group", "push"],
)
def test_event_diff_selects_only_its_changes(
    tmp_path: Path,
    event: str,
    *,
    expected: bool,
) -> None:
    git(tmp_path, "init")
    git(tmp_path, "config", "user.name", "CI test")
    git(tmp_path, "config", "user.email", "ci@example.invalid")
    (tmp_path / "README.md").write_text("base\n", encoding="utf-8")
    git(tmp_path, "add", ".")
    git(tmp_path, "commit", "-m", "base")
    common = git(tmp_path, "rev-parse", "HEAD")
    (tmp_path / "docs").mkdir()
    document = tmp_path / "docs" / "design note.md"
    document.write_text("feature\n", encoding="utf-8")
    git(tmp_path, "add", ".")
    git(tmp_path, "commit", "-m", "documentation")
    head = git(tmp_path, "rev-parse", "HEAD")
    git(tmp_path, "switch", "-c", "base-only", common)
    (tmp_path / "Cargo.lock").write_text("base-only\n", encoding="utf-8")
    git(tmp_path, "add", ".")
    git(tmp_path, "commit", "-m", "base-only change")
    base = git(tmp_path, "rev-parse", "HEAD")
    payloads: dict[str, dict[str, object]] = {
        "pull_request": {
            "pull_request": {"base": {"sha": base}, "head": {"sha": head}}
        },
        "merge_group": {"merge_group": {"base_sha": common, "head_sha": base}},
        "push": {"before": common, "after": base},
    }

    flags = ci_selection.plan(tmp_path, event, payloads[event])

    assert flags == ci_selection.classify(["Cargo.lock"] if expected else [])


@pytest.mark.parametrize(
    ("event", "ref", "delegated", "expected"),
    [
        ("pull_request", "refs/pull/1/merge", "true", "false"),
        ("push", "refs/heads/main", "true", "true"),
        ("push", "refs/heads/feature", "true", "false"),
        ("push", "refs/heads/main", "false", "false"),
        ("workflow_dispatch", "refs/heads/main", "true", "false"),
    ],
)
def test_plan_cli_outputs_are_complete_and_cgroup_is_trusted_push_only(
    tmp_path: Path,
    event: str,
    ref: str,
    delegated: str,
    expected: str,
) -> None:
    payload = tmp_path / "event.json"
    payload.write_text("{}", encoding="utf-8")
    output = tmp_path / "output.txt"
    environment = os.environ | {
        "GITHUB_EVENT_NAME": event,
        "GITHUB_REF": ref,
        "GITHUB_EVENT_PATH": str(payload),
        "GITHUB_OUTPUT": str(output),
        "CI_CGROUP": delegated,
    }

    result = subprocess.run(
        [sys.executable, "-m", "tools.ci_selection", "plan"],
        env=environment,
        check=False,
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=60,
    )

    values = dict(line.split("=", 1) for line in output.read_text().splitlines())

    assert result.returncode == 0
    assert set(values) == {*ci_selection.CATEGORIES, "cgroup"}
    assert all(values[key] == "true" for key in ci_selection.CATEGORIES)
    assert values["cgroup"] == expected


@pytest.mark.parametrize("payload", ["{", "null", "[]"])
def test_aggregate_cli_rejects_malformed_json(payload: str) -> None:
    result = subprocess.run(
        [sys.executable, "-m", "tools.ci_selection", "aggregate"],
        input=payload,
        capture_output=True,
        text=True,
        encoding="utf-8",
        check=False,
        timeout=60,
    )

    assert result.returncode == 1


@pytest.mark.parametrize(("base", "head"), [("", "head"), ("base", "-flag")])
def test_diff_rejects_invalid_revision_arguments(
    tmp_path: Path, base: str, head: str
) -> None:
    with pytest.raises(ValueError, match="Missing or invalid revision"):
        ci_selection.changed_paths(tmp_path, base, head, merge_base=False)


def test_diff_requires_git(tmp_path: Path, mocker: MockerFixture) -> None:
    original_which_spec = ci_selection.shutil.which
    mocker.patch.object(
        ci_selection.shutil,
        "which",
        create_autospec(original_which_spec, side_effect=lambda _: None),
    )
    with pytest.raises(FileNotFoundError, match="Git is required"):
        ci_selection.changed_paths(tmp_path, "base", "head", merge_base=False)


def test_revision_requires_string() -> None:
    with pytest.raises(TypeError):
        ci_selection.revision(None)


def test_aggregate_rejects_nonobject_needs() -> None:
    assert ci_selection.aggregate({"changes": []}) == ["Malformed CI results"]


def test_plan_cli_missing_event_file_selects_all(
    mocker: MockerFixture, capsys: pytest.CaptureFixture[str]
) -> None:
    mocker.patch.object(sys, "argv", ["ci-selection", "plan"])
    mocker.patch.dict(os.environ)
    os.environ.pop("GITHUB_EVENT_PATH", None)
    mocker.patch.dict(os.environ)
    os.environ.pop("GITHUB_OUTPUT", None)
    assert ci_selection.main() == 0
    outputs = json.loads(capsys.readouterr().out)
    assert all(outputs.get(key) for key in ci_selection.CATEGORIES)


@pytest.mark.parametrize("value", [None, "", "True", "garbage"])
def test_one_invalid_planner_output_fails_closed(value: object) -> None:
    outputs: dict[str, object] = dict.fromkeys(ci_selection.CATEGORIES, "false")
    outputs["python"] = value
    needs = needs_for(ci_selection.classify([]))
    needs["changes"]["outputs"] = outputs

    errors = ci_selection.aggregate(needs)

    assert errors


@pytest.mark.parametrize(
    "value",
    [{1: "value"}, {None: "value"}],
    ids=["integer-key", "null-key"],
)
def test_object_mapping_rejects_non_json_objects(value: object) -> None:
    with pytest.raises(TypeError):
        ci_selection.object_mapping(value)


def test_push_with_documentation_only_diff_selects_no_checks(tmp_path: Path) -> None:
    git(tmp_path, "init")
    git(tmp_path, "config", "user.name", "CI test")
    git(tmp_path, "config", "user.email", "ci@example.invalid")
    (tmp_path / "CONTRIBUTING.md").write_text("base\n", encoding="utf-8")
    git(tmp_path, "add", ".")
    git(tmp_path, "commit", "-m", "base")
    base = git(tmp_path, "rev-parse", "HEAD")
    (tmp_path / "CONTRIBUTING.md").write_text("updated\n", encoding="utf-8")
    git(tmp_path, "add", ".")
    git(tmp_path, "commit", "-m", "documentation")
    head = git(tmp_path, "rev-parse", "HEAD")

    flags = ci_selection.plan(tmp_path, "push", {"before": base, "after": head})

    assert flags == dict.fromkeys(ci_selection.CATEGORIES, False)


def test_push_cli_without_ref_disables_cgroup(
    tmp_path: Path, mocker: MockerFixture, capsys: pytest.CaptureFixture[str]
) -> None:
    event = tmp_path / "event.json"
    event.write_text("{}", encoding="utf-8")
    mocker.patch.object(sys, "argv", ["ci-selection", "plan"])
    mocker.patch.dict(
        os.environ,
        {
            "GITHUB_EVENT_NAME": "push",
            "GITHUB_EVENT_PATH": str(event),
            "CI_CGROUP": "true",
        },
        clear=True,
    )

    result = ci_selection.main()

    assert result == 0
    assert json.loads(capsys.readouterr().out) == {
        **dict.fromkeys(ci_selection.CATEGORIES, True),
        "cgroup": False,
    }
