from __future__ import annotations

import json
import shlex
from pathlib import Path

import pytest
import yaml

from tools.ci_selection import CATEGORIES, classify, selected_jobs

ROOT = Path(__file__).resolve().parents[1]


@pytest.mark.parametrize("filename", ["ci.yml", "non-linux-ci.yml"])
def test_rust_job_checks_generated_cli_reference(filename: str) -> None:
    workflow = yaml.safe_load(
        (ROOT / ".github/workflows" / filename).read_text(encoding="utf-8")
    )
    steps = workflow["jobs"]["rust"]["steps"]

    assert any(
        step.get("run")
        == (
            "cargo run --locked -p hoimin-cli "
            "--example generate_cli_reference -- --check"
        )
        for step in steps
    ), filename


def test_non_linux_performance_gate_uses_bash_for_runner_temp() -> None:
    workflow = yaml.safe_load(
        (ROOT / ".github/workflows/non-linux-ci.yml").read_text(encoding="utf-8")
    )
    steps = workflow["jobs"]["rust"]["steps"]
    gate = next(step for step in steps if step.get("name") == "Performance shape gates")

    assert gate["shell"] == "bash"
    assert '"$RUNNER_TEMP/performance-gates"' in gate["run"]


@pytest.mark.parametrize(
    ("filename", "name"),
    [("ci.yml", "changes"), ("ci.yml", "result"), ("release.yml", "changes")],
    ids=["ci-planner", "ci-aggregate", "release-planner"],
)
def test_planner_and_aggregate_explicitly_install_python_314(
    filename: str, name: str
) -> None:
    workflow = yaml.safe_load(
        (ROOT / ".github/workflows" / filename).read_text(encoding="utf-8")
    )
    steps = workflow["jobs"][name]["steps"]
    setup = next(
        i
        for i, step in enumerate(steps)
        if step.get("uses", "").startswith("astral-sh/setup-uv@")
    )

    assert steps[setup]["with"]["python-version"] == "3.14"
    assert all(
        "python tools/ci_selection.py" not in step.get("run", "")
        for step in steps[:setup]
    )


def test_aggregate_waits_for_every_planned_job_even_when_upstream_fails() -> None:
    workflow = yaml.safe_load(
        (ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
    )
    jobs = workflow["jobs"]
    gate = jobs["result"]

    selected_jobs_result = selected_jobs(dict.fromkeys(CATEGORIES, True), cgroup=True)

    assert gate["if"] == "always()"
    assert set(gate["needs"]) == {"changes"} | set(selected_jobs_result)
    assert gate["name"] == "CI result"
    assert "toJSON(needs)" in str(gate["steps"])


def test_main_release_runs_ci_from_the_event_commit_with_read_permissions() -> None:
    release = yaml.safe_load(
        (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
    )
    main_ci = release["jobs"].get("main-ci")

    assert main_ci == {
        "name": "Main CI",
        "if": "github.event_name == 'push' && github.ref == 'refs/heads/main'",
        "uses": "./.github/workflows/ci.yml",
        "permissions": {"contents": "read"},
    }


def test_formal_only_changes_run_release_audit_wiring_checks() -> None:
    flags = classify(["formal/HoiminOracle/corpus/pypi-artifact-handoff.jsonl"])
    selected = selected_jobs(flags, cgroup=False)
    assert selected["quality"]
    assert selected["lean-audit"]
    assert selected["workflow-lint"]
    assert selected["wheel-smoke"] is False

    workflow = yaml.safe_load(
        (ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
    )
    job = workflow["jobs"]["workflow-lint"]
    assert "if" not in job
    step = next(
        step
        for step in job["steps"]
        if step.get("name") == "Check release audit wiring"
    )
    assert "if" not in step
    assert shlex.split(step["run"]) == [
        "uv",
        "run",
        "--frozen",
        "--no-sync",
        "pytest",
        "tests/test_ci_workflow.py::test_bounded_audit_covers_every_module_and_generator",
        "tests/test_ci_workflow.py::test_release_artifact_replays_run_without_formal_changes",
        "tests/test_ci_workflow.py::test_release_model_correspondence_is_selected",
    ]


def test_quint_model_shards_and_replays_run_independently() -> None:
    workflow = yaml.safe_load(
        (ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
    )
    jobs = workflow["jobs"]
    job = jobs["quint"]
    replay_job = jobs["quint-replay"]
    strategy = job["strategy"]
    shards = strategy["matrix"]["shard"]
    steps = job["steps"]
    verify = next(
        step for step in steps if "tools/verify_quint.py" in step.get("run", "")
    )

    def is_replay(step: dict[str, object]) -> bool:
        run = str(step.get("run", ""))
        return "cargo test " in run or "tools/verify_quint_connect.py" in run

    replays = [step for step in replay_job["steps"] if is_replay(step)]
    artifact = next(
        step for step in steps if "upload-artifact@" in step.get("uses", "")
    )

    assert strategy["fail-fast"] is False
    assert len(shards) == 4
    assert shards == list(range(1, len(shards) + 1))
    assert job["name"] == f"Quint and TLC (${{{{ matrix.shard }}}}/{len(shards)})"
    assert "if" not in verify
    assert verify["env"]["QUINT_SHARD_INDEX"] == "${{ matrix.shard }}"
    assert verify["run"] == (
        f'python -u tools/verify_quint.py --shard "$QUINT_SHARD_INDEX" {len(shards)}'
    )
    assert not any(is_replay(step) for step in steps)
    assert replay_job["needs"] == job["needs"] == "changes"
    assert replay_job["if"] == job["if"] == "needs.changes.outputs.formal == 'true'"
    assert len(replays) == 6
    assert all("if" not in step for step in replays)
    assert all(not step.get("continue-on-error", False) for step in replays)
    assert "${{ matrix.shard }}" in artifact["with"]["name"]


def test_creusot_job_has_bounded_native_setup_and_failure_diagnostics() -> None:
    workflow = yaml.safe_load(
        (ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
    )
    job = workflow["jobs"]["creusot"]
    steps = job["steps"]

    assert job["runs-on"] == "ubuntu-latest"
    assert job["timeout-minutes"] == 30
    assert "changes" in job["needs"]
    assert "needs.changes.outputs.creusot == 'true'" in job["if"]
    assert any("docker build" in step.get("run", "") for step in steps)
    assert any("tools/verify_creusot.py" in step.get("run", "") for step in steps)
    assert any(
        step.get("if") == "failure()"
        and "actions/upload-artifact@" in step.get("uses", "")
        for step in steps
    )
    assert "creusot" in workflow["jobs"]["result"]["needs"]


@pytest.mark.parametrize(
    "input_path",
    [
        "formal/creusot/Dockerfile",
        "formal/creusot/toolchain.json",
        "formal/creusot/install*.sh",
        "formal/creusot/configure.sh",
        "formal/creusot/why3find.json",
        "formal/creusot/why3.conf",
        "formal/creusot/creusot_why3.conf",
        "tools/creusot_environment.py",
    ],
)
def test_creusot_image_cache_keys_include_every_effective_recipe_input(
    input_path: str,
) -> None:
    workflow = yaml.safe_load(
        (ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
    )
    steps = workflow["jobs"]["creusot"]["steps"]
    cache_keys = [
        step["with"]["key"]
        for step in steps
        if step.get("uses", "").startswith(
            ("actions/cache/restore@", "actions/cache/save@")
        )
    ]

    assert len(cache_keys) == 2
    assert cache_keys[0] == cache_keys[1]
    assert f"'{input_path}'" in cache_keys[0]


def test_heavy_checks_and_rust_quality_are_selected_from_change_outputs() -> None:
    workflow = yaml.safe_load(
        (ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
    )
    jobs = workflow["jobs"]
    rust_steps = [
        step for step in jobs["quality"]["steps"] if "cargo " in step.get("run", "")
    ]

    assert len(rust_steps) == 4
    assert all(
        step["if"] == "needs.changes.outputs.rust == 'true'" for step in rust_steps
    )


def test_preview_cancellation_and_publication_are_separate() -> None:
    ci = yaml.safe_load((ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8"))
    release = yaml.safe_load(
        (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
    )

    assert "github.run_id" in ci["concurrency"]["group"]
    assert (
        "github.event_name == 'push' && github.sha" in release["concurrency"]["group"]
    )
    assert release["jobs"]["changes"].get("permissions", {"contents": "read"}) == {
        "contents": "read"
    }
    assert release["jobs"]["prepare"].get("permissions", {"contents": "read"}) == {
        "contents": "read"
    }
    assert "needs.changes.outputs.distribution" in release["jobs"]["prepare"]["if"]


def test_fork_checks_use_read_permissions_without_secrets_or_oidc() -> None:
    ci = (ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
    workflow = yaml.safe_load(ci)

    assert workflow["permissions"] == {"contents": "read"}
    assert "secrets." not in ci
    assert "id-token:" not in ci
    assert all("permissions" not in job for job in workflow["jobs"].values())
    release = yaml.safe_load(
        (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
    )
    write_jobs = {
        name
        for name, job in release["jobs"].items()
        if job.get("permissions", {}).get("contents") == "write"
    }

    assert write_jobs == {"reserve", "publish"}
    merged = release["jobs"]["merged-commit"]
    assert merged["needs"] == "main-ci"
    assert merged["if"] == (
        "github.repository == 'HayaoSuzuki/hoimin' && "
        "github.event_name == 'push' && github.ref == 'refs/heads/main' && "
        "needs.main-ci.result == 'success'"
    )


def test_renovate_uses_the_same_three_day_wait_for_all_dependency_types() -> None:
    sections: list[dict[str, object]] = []

    def collect_section(section: dict[str, object]) -> dict[str, object]:
        sections.append(section)
        return section

    renovate = json.loads(
        (ROOT / "renovate.json").read_text(encoding="utf-8"),
        object_hook=collect_section,
    )

    assert renovate["minimumReleaseAge"] == "3 days"
    assert renovate["internalChecksFilter"] == "strict"
    assert renovate["vulnerabilityAlerts"]["enabled"] is True
    # Neither manager settings nor nested package rules may override the default.
    for section in sections:
        if section is not renovate:
            assert "minimumReleaseAge" not in section


@pytest.mark.parametrize("name", ["windows-wheel", "linux-wheel", "macos-wheel"])
def test_sbom_tool_path_is_scoped_to_capture_steps(name: str) -> None:
    workflow = yaml.safe_load(
        (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
    )
    steps = workflow["jobs"][name]["steps"]
    install = next(
        step for step in steps if step.get("name") == "Install pinned SBOM generator"
    )

    capture = next(
        step
        for step in steps
        if step.get("name") == "Generate and validate release SBOMs"
    )
    script = capture["run"]

    assert "GITHUB_PATH" not in install["run"]
    assert script.index("export PATH=") < script.index("python tools/capture_sbom.py")


def test_windows_sbom_capture_converts_runner_temp_to_posix_path() -> None:
    workflow = yaml.safe_load(
        (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
    )
    windows_steps = workflow["jobs"]["windows-wheel"]["steps"]
    windows_capture = next(
        step
        for step in windows_steps
        if step.get("name") == "Generate and validate release SBOMs"
    )

    assert 'cygpath -u "$RUNNER_TEMP"' in windows_capture["run"]


def test_rust_ci_tests_both_python_versions_without_artifact_collisions() -> None:
    workflow = yaml.safe_load(
        (ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
    )
    rust = workflow["jobs"]["rust"]
    setup = next(
        step
        for step in rust["steps"]
        if step.get("uses", "").startswith("astral-sh/setup-uv@")
    )
    upload = next(
        step
        for step in rust["steps"]
        if step.get("uses", "").startswith("actions/upload-artifact@")
    )

    assert rust["strategy"]["matrix"]["python"] == ["3.14", "3.15"]
    assert setup["with"]["python-version"] == "${{ matrix.python }}"
    assert "${{ matrix.python }}" in upload["with"]["name"]


@pytest.mark.parametrize(
    ("filename", "name"),
    [
        ("ci.yml", "wheel-smoke"),
        ("non-linux-ci.yml", "wheel-smoke"),
        ("release.yml", "windows-wheel"),
        ("release.yml", "linux-wheel"),
        ("release.yml", "macos-wheel"),
    ],
    ids=["ci", "manual", "windows", "linux", "macos"],
)
def test_same_wheel_is_smoked_on_315_in_every_supported_platform_job(
    filename: str, name: str
) -> None:
    command = (
        "uv run --no-project --python 3.15 --with packaging==26.4 "
        "python tests/wheel_smoke.py"
    )
    workflow = yaml.safe_load(
        (ROOT / ".github/workflows" / filename).read_text(encoding="utf-8")
    )
    steps = workflow["jobs"][name]["steps"]
    old = next(
        i
        for i, step in enumerate(steps)
        if step.get("run") == "uv run --frozen --no-sync python tests/wheel_smoke.py"
    )
    new = next(i for i, step in enumerate(steps) if step.get("run") == command)

    assert new == old + 1, (filename, name)
    assert not steps[new].get("continue-on-error", False)


def test_renovate_preserves_both_supported_python_minor_lines() -> None:
    config = json.loads((ROOT / "renovate.json").read_text(encoding="utf-8"))
    rules = [
        rule
        for rule in config["packageRules"]
        if "actions/python-versions" in rule.get("matchPackageNames", [])
    ]

    assert any(rule.get("allowedVersions") == ">=3.14 <3.16" for rule in rules)
    assert any(
        set(rule.get("matchUpdateTypes", [])) == {"major", "minor"}
        and rule.get("enabled") is False
        for rule in rules
    )
    assert all(
        not ("allowedVersions" in rule and "matchUpdateTypes" in rule) for rule in rules
    )


@pytest.mark.parametrize(
    "name",
    sorted(
        set(selected_jobs(dict.fromkeys(CATEGORIES, True), cgroup=True))
        - {"quality", "workflow-lint"}
    ),
)
def test_heavy_job_is_selected_from_change_output(name: str) -> None:
    workflow = yaml.safe_load(
        (ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
    )

    job = workflow["jobs"][name]

    assert "changes" in job["needs"]
    assert "needs.changes.outputs." in job["if"]


@pytest.mark.parametrize("filename", ["ci.yml", "release.yml"])
def test_preview_concurrency_cancels_only_pull_requests(filename: str) -> None:
    workflow = yaml.safe_load(
        (ROOT / ".github/workflows" / filename).read_text(encoding="utf-8")
    )

    concurrency = workflow["concurrency"]

    assert "github.event.pull_request.number" in concurrency["group"]
    assert (
        concurrency["cancel-in-progress"]
        == "${{ github.event_name == 'pull_request' }}"
    )


@pytest.mark.parametrize("name", ["windows-wheel", "linux-wheel", "macos-wheel"])
def test_release_uploads_both_python_smoke_reports(name: str) -> None:
    workflow = yaml.safe_load(
        (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
    )
    steps = workflow["jobs"][name]["steps"]
    new = next(
        i for i, step in enumerate(steps) if "--python 3.15" in step.get("run", "")
    )
    upload = next(
        step
        for step in steps[new + 1 :]
        if step.get("uses", "").startswith("actions/upload-artifact@")
    )

    assert steps[new]["env"] == {"HOIMIN_SMOKE_REPORT": "wheel-smoke-315.json"}
    assert upload["with"]["path"] == "wheel-smoke*.json"
