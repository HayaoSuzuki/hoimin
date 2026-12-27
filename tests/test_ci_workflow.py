from __future__ import annotations

import hashlib
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tomllib
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from typing import TypedDict, TypeGuard
from unittest.mock import create_autospec

import pytest
import yaml
from hypothesis import example, given, settings
from hypothesis import strategies as st
from pytest_mock import MockerFixture

from formal.HoiminOracle.tools import lean_resource_guard

ROOT = Path(__file__).resolve().parents[1]
CI_WORKFLOW = ROOT / ".github" / "workflows" / "ci.yml"
FUZZ_WORKFLOW = ROOT / ".github" / "workflows" / "fuzz.yml"
NON_LINUX_CI_WORKFLOW = ROOT / ".github" / "workflows" / "non-linux-ci.yml"
RELEASE_WORKFLOW = ROOT / ".github" / "workflows" / "release.yml"
DEVELOPMENT_GUIDE = ROOT / "docs" / "development" / "guides" / "contributing.md"
CARGO_MANIFEST = ROOT / "Cargo.toml"
VERIFIED_RELEASE_DOWNLOAD = {
    "artifact-ids": (
        "${{ needs.validate.outputs.artifact-id || 'missing-artifact-id' }}"
    ),
    "path": "release-archive",
    "skip-decompress": True,
}
RUST_TOOLCHAIN = ROOT / "rust-toolchain.toml"
LEAN_ORACLE = ROOT / "formal" / "HoiminOracle"
LEAN_LIBRARIES = ("HoiminOracle", "ReleaseOracle")
LEAN_LAKEFILE = LEAN_ORACLE / "lakefile.toml"
LEAN_TOOLCHAIN = LEAN_ORACLE / "lean-toolchain"
STABLE_CANARY_WORKFLOW = ROOT / ".github" / "workflows" / "rust-stable-canary.yml"
REPOSITORY_RUST_JOBS = {
    "quint-connect",
    "quint-replay",
    "boundary-contracts",
    "quality",
    "rust",
    "contracts",
    "core-dependency-purity",
    "wheel-smoke",
    "linux-best-effort",
}
COMPATIBILITY_RUST_JOBS = {"rust-shuffle", "fuzz"}
LEAN_JOBS = {"lean-audit"}
AUTOMATIC_LINUX_MATRIX_JOBS = {
    "quality",
    "rust",
    "core-dependency-purity",
    "wheel-smoke",
}
MANUAL_NON_LINUX_MATRIX_JOBS = {
    "quality": ["windows-latest", "macos-15"],
    "rust": ["macos-15"],
    "wheel-smoke": ["windows-latest", "macos-15"],
}
MANUAL_NON_LINUX_JOB_NAMES = {
    "quality": "Manual quality (${{ matrix.os }})",
    "rust": "Manual Rust (${{ matrix.os }}, Python ${{ matrix.python }})",
    "windows-rust": (
        "Manual Rust (Windows, Python ${{ matrix.python }}, ${{ matrix.suite }})"
    ),
    "core-dependency-purity": ("Manual core dependency purity (windows-latest)"),
    "wheel-smoke": "Manual wheel smoke (${{ matrix.os }})",
}
CHECKOUT_ACTION = "actions/checkout"
SETUP_UV_ACTION = "astral-sh/setup-uv"
CACHED_UV_SETUP = {
    "uses": SETUP_UV_ACTION,
    "with": {
        "python-version": "3.14",
        "activate-environment": True,
        "enable-cache": True,
    },
}
LEAN_CACHE_ACTION = "actions/cache"
CACHE_RESTORE_ACTION = "actions/cache/restore"
CACHE_SAVE_ACTION = "actions/cache/save"
LEAN_ELAN_VERSION = "v4.1.2"
LEAN_CORPUS_BY_EXECUTABLE = {
    "generate": "corpus/state-machine.jsonl",
    "generate_budget": "corpus/budget-cleanup.jsonl",
    "generate_resume_budget": "corpus/resume-budget.jsonl",
    "generate_session": "corpus/session-recovery.jsonl",
    "generate_source_order": "corpus/source-order.jsonl",
    "generate_shutdown": "corpus/shutdown-orchestration.jsonl",
    "generate_workspace": "corpus/workspace-lifecycle.jsonl",
    "generate_glob_selection": "corpus/glob-selection.jsonl",
    "generate_result_lifecycle": "corpus/result-lifecycle.jsonl",
    "generate_candidate_ranking": "corpus/candidate-ranking.jsonl",
    "generate_schema_migration": "corpus/schema-migration-concurrency.jsonl",
    "generate_binding_flow": "corpus/binding-flow-joins.jsonl",
    "generate_annotation_scope": "corpus/annotation-scope-correspondence.jsonl",
    "generate_exception_match_binding": (
        "corpus/exception-match-binding-correspondence.jsonl"
    ),
    "generate_analysis_diagnostics": "corpus/analysis-diagnostics.jsonl",
    "generate_candidate_dispatch": "corpus/candidate-dispatch.jsonl",
    "generate_worker_settlement": "corpus/worker-settlement.jsonl",
    "generate_completion": "corpus/completion.jsonl",
    "generate_top_budget_projection": "corpus/top-budget-projection.jsonl",
    "generate_progress_decision": "corpus/progress-decision.jsonl",
    "generate_survivor_review": "corpus/survivor-review.jsonl",
    "generate_progress_input": "corpus/progress-input.jsonl",
    "generate_nested_try_flow": "corpus/nested-try-flow.jsonl",
    "generate_nested_match_exits": "corpus/nested-match-exits.jsonl",
    "generate_multiple_handler_joins": "corpus/multiple-handler-joins.jsonl",
    "generate_report_sequence": "corpus/report-sequence.jsonl",
    "generate_report_archive_frame": "corpus/report-archive-frame.jsonl",
    "generate_report_archive_byte": "corpus/report-archive-byte.jsonl",
    "generate_report_archive_stored": "corpus/report-archive-stored.jsonl",
    "generate_report_payload_shape": "corpus/report-payload-shape.jsonl",
    "generate_release_tag_push": "corpus/release-tag-push.jsonl",
    "generate_release_tag_timeout": "corpus/release-tag-timeout.jsonl",
    "generate_release_tag_snapshot": "corpus/release-tag-snapshot.jsonl",
    "generate_release_ancestry": "corpus/release-ancestry.jsonl",
    "generate_release_attestation": "corpus/release-attestation.jsonl",
    "generate_smoke_artifact": "corpus/smoke-artifact.jsonl",
    "generate_smoke_report_wire": "corpus/smoke-report-wire.jsonl",
    "generate_build_attestation_staging": "corpus/build-attestation-staging.jsonl",
    "generate_pypi_index_verification": "corpus/pypi-index-verification.jsonl",
    "generate_pypi_propagation": "corpus/pypi-propagation.jsonl",
    "generate_pypi_publication": "corpus/pypi-publication.jsonl",
    "generate_pypi_upload_transport": "corpus/pypi-upload-transport.jsonl",
    "generate_pypi_artifact_handoff": "corpus/pypi-artifact-handoff.jsonl",
    "generate_pypi_artifact_producer": "corpus/pypi-artifact-producer.jsonl",
    "generate_github_release_publication": "corpus/github-release-publication.jsonl",
    "generate_release_maintenance": "corpus/release-maintenance.jsonl",
    "generate_release_artifact_handoff": "corpus/release-artifact-handoff.jsonl",
    "generate_release_dispatch": "corpus/release-dispatch.jsonl",
    "generate_release_checksum": "corpus/release-checksum.jsonl",
    "generate_wheel_validation": "corpus/wheel-validation.jsonl",
    "generate_release_admission": "corpus/release-admission.jsonl",
    "generate_sbom_graph": "corpus/sbom-graph.jsonl",
    "generate_sbom_capture": "corpus/sbom-capture.jsonl",
    "generate_sbom_finalize": "corpus/sbom-finalize.jsonl",
    "generate_sbom_assembly": "corpus/sbom-assembly.jsonl",
    "generate_release_manifest_write": "corpus/release-manifest-write.jsonl",
    "generate_release_package": "corpus/release-package.jsonl",
    "generate_release_wheel_stage": "corpus/release-wheel-stage.jsonl",
    "generate_pypi_wheel_preparation": "corpus/pypi-wheel-preparation.jsonl",
    "generate_release_version_write": "corpus/release-version-write.jsonl",
    "generate_compound_pattern_guards": "corpus/compound-pattern-guards.jsonl",
    "generate_except_star_flow": "corpus/except-star-flow.jsonl",
    "generate_bounded_candidate_discovery": (
        "corpus/bounded-candidate-discovery.jsonl"
    ),
    "generate_mutation_score_exit_policy": ("corpus/mutation-score-exit-policy.jsonl"),
    "generate_output_retention": "corpus/output-retention.jsonl",
    "generate_candidate_span": "corpus/candidate-span-preservation.jsonl",
    "generate_changed_target": "corpus/changed-target-composition.jsonl",
    "generate_changed_context": "corpus/changed-context.jsonl",
    "generate_changed_lines": "corpus/changed-lines.jsonl",
    "generate_process_output": "corpus/process-output-outcome.jsonl",
    "generate_timeout_limit": "corpus/timeout-limit.jsonl",
    "generate_disk_guard": "corpus/disk-guard-lifecycle.jsonl",
    "generate_cleanup_capability": "corpus/cleanup-capability.jsonl",
    "generate_empty_directory": "corpus/empty-directory.jsonl",
    "generate_comprehension_bindings": "corpus/comprehension-bindings.jsonl",
    "generate_performance_cost": "corpus/performance-cost.jsonl",
    "generate_valid_python": "corpus/valid-python.jsonl",
    "generate_collection_annotation": "corpus/collection-annotation.jsonl",
    "generate_implicit_finally": "corpus/implicit-finally.jsonl",
    "generate_with_suppression": "corpus/with-suppression.jsonl",
    "generate_deferred_annotation": "corpus/deferred-annotation.jsonl",
    "generate_evaluation_order": "corpus/evaluation-order.jsonl",
    "generate_declaration_only": "corpus/declaration-only.jsonl",
    "generate_resume_copy": "corpus/resume-copy.jsonl",
    "generate_nullable_gate": "corpus/nullable-gate.jsonl",
    "generate_prepared_namespace": "corpus/prepared-namespace.jsonl",
    "generate_paging": "corpus/paging.jsonl",
    "generate_line_diverse": "corpus/line-diverse.jsonl",
    "generate_method_call_remove": "corpus/method-call-remove.jsonl",
    "generate_function_return_constant": "corpus/function-return-constant.jsonl",
    "generate_prepared_annotation_import": "corpus/prepared-annotation-import.jsonl",
    "generate_private_annotation_import": "corpus/private-annotation-import.jsonl",
    "generate_environment_fingerprint": "corpus/environment-fingerprint.jsonl",
    "generate_resume_diagnostic": "corpus/resume-diagnostic.jsonl",
    "generate_run_fingerprint": "corpus/run-fingerprint.jsonl",
    "generate_plan_records": "corpus/plan-records.jsonl",
    "generate_plan_verify": "corpus/plan-verify.jsonl",
    "generate_plan_discovery_budget": "corpus/plan-discovery-budget.jsonl",
    "generate_verify_selection_flow": "corpus/verify-selection-flow.jsonl",
    "generate_workspace_integrity": "corpus/workspace-integrity.jsonl",
    "generate_workspace_restore": "corpus/workspace-restore.jsonl",
    "generate_worker_recovery": "corpus/worker-recovery.jsonl",
    "generate_workspace_capacity": "corpus/workspace-capacity.jsonl",
    "generate_worker_grant_publication": "corpus/worker-grant-publication.jsonl",
    "generate_workspace_mutation": "corpus/workspace-mutation.jsonl",
    "generate_workspace_mutation_write": "corpus/workspace-mutation-write.jsonl",
    "generate_worker_environment": "corpus/worker-environment.jsonl",
    "generate_workspace_selection": "corpus/workspace-selection.jsonl",
    "generate_fingerprint_preflight": "corpus/fingerprint-preflight.jsonl",
    "generate_session_artifacts": "corpus/session-artifacts.jsonl",
    "generate_session_admission": "corpus/session-admission.jsonl",
    "generate_session_wal_admission": "corpus/session-wal-admission.jsonl",
    "generate_session_wal_retry": "corpus/session-wal-retry.jsonl",
    "generate_session_uri": "corpus/session-uri.jsonl",
    "generate_session_header": "corpus/session-header.jsonl",
    "generate_session_catalog": "corpus/session-catalog.jsonl",
    "generate_session_configuration": "corpus/session-configuration.jsonl",
    "generate_stored_result": "corpus/stored-result.jsonl",
    "generate_resume_selection": "corpus/resume-selection.jsonl",
    "generate_resume_recheck": "corpus/resume-recheck.jsonl",
    "generate_finish_transaction": "corpus/finish-transaction.jsonl",
    "generate_begin_transaction": "corpus/begin-transaction.jsonl",
    "generate_persist_transaction": "corpus/persist-transaction.jsonl",
    "generate_session_dispatch": "corpus/session-dispatch.jsonl",
    "generate_process_group": "corpus/process-group.jsonl",
    "generate_cgroup_cleanup": "corpus/cgroup-cleanup.jsonl",
    "generate_cgroup_member": "corpus/cgroup-member.jsonl",
    "generate_cgroup_subtree_removal": "corpus/cgroup-subtree-removal.jsonl",
    "generate_cgroup_lifecycle": "corpus/cgroup-lifecycle.jsonl",
    "generate_cgroup_startup": "corpus/cgroup-startup.jsonl",
    "generate_exception_hierarchy": "corpus/exception-hierarchy.jsonl",
    "generate_sampling": "corpus/sampling.jsonl",
    "generate_reduce_spec": "corpus/reduce-spec.jsonl",
    "generate_worker_metrics": "corpus/worker-metrics.jsonl",
    "generate_database_isolation": "corpus/database-isolation.jsonl",
    "generate_managed_environment": "corpus/managed-environment.jsonl",
    "generate_environment_disposal": "corpus/environment-disposal.jsonl",
}
LEAN_SENSITIVITY_EXECUTABLES = {
    name
    for name in LEAN_CORPUS_BY_EXECUTABLE
    if name not in {"generate", "generate_budget", "generate_workspace"}
}
UPLOAD_ARTIFACT_ACTION = "actions/upload-artifact"
WHEEL_SMOKE_COMMAND = "uv run --frozen --no-sync python tests/wheel_smoke.py"
MANUAL_NON_LINUX_CI_COMMAND = "gh workflow run non-linux-ci.yml --ref <REF>"


def bash_executable() -> str:
    if os.name != "nt":
        return "bash"

    git = shutil.which("git")
    if git is not None:
        candidate = Path(git).resolve().parents[1] / "bin" / "bash.exe"
        if candidate.is_file():
            return str(candidate)

    bash = shutil.which("bash")
    assert bash is not None, "Git Bash is required to execute workflow fixtures"
    return bash


def git_bash_path(path: Path) -> str:
    resolved = path.resolve()
    if os.name != "nt":
        return str(resolved)

    drive, tail = os.path.splitdrive(resolved)
    assert drive, f"Git Bash fixture path must be on a drive: {resolved}"
    return f"/{drive[0].lower()}{tail.replace(os.sep, '/')}"


def job_block(workflow: str, job_name: str) -> str:
    marker = f"  {job_name}:\n"
    start = workflow.index(marker)
    following = workflow[start + len(marker) :]
    next_job = re.search(r"^  [a-z0-9-]+:\n", following, re.MULTILINE)
    end = len(workflow) if next_job is None else start + len(marker) + next_job.start()
    return workflow[start:end]


def is_string_mapping(value: object) -> TypeGuard[dict[str, object]]:
    return isinstance(value, dict) and all(isinstance(key, str) for key in value)


def mapping(value: object) -> dict[str, object]:
    assert is_string_mapping(value), "expected a mapping with string keys"
    return value


def sequence(value: object) -> list[object]:
    assert isinstance(value, list), "expected a list"
    return list(value)


def string(value: object) -> str:
    assert isinstance(value, str), "expected a string"
    return value


def string_list(value: object) -> list[str]:
    return [string(item) for item in sequence(value)]


def workflow_document(workflow: str) -> dict[object, object]:
    decoded: object = yaml.safe_load(workflow)
    assert isinstance(decoded, dict), "workflow must be a mapping"
    return dict(decoded.items())


def workflow_jobs(document: dict[object, object]) -> dict[str, dict[str, object]]:
    return {name: mapping(job) for name, job in mapping(document["jobs"]).items()}


def job_steps(job: dict[str, object]) -> list[dict[str, object]]:
    return [mapping(step) for step in sequence(job.get("steps", []))]


def named_step(job: dict[str, object], name: str) -> dict[str, object]:
    return next(step for step in job_steps(job) if step.get("name") == name)


class LeanCall(TypedDict):
    argv: list[str]
    cwd: str


def lean_calls(path: Path) -> list[LeanCall]:
    if not path.exists():
        return []
    fields = path.read_bytes().decode("utf-8").split("\0")
    assert fields.pop() == "", "incomplete workflow invocation record"
    values = iter(fields)
    calls: list[LeanCall] = []
    for cwd in values:
        count = int(next(values))
        calls.append(
            {
                "argv": [next(values) for _ in range(count)],
                "cwd": str(Path(cwd).resolve()),
            }
        )
    return calls


def lean_gate_invocations(
    tmp_path: Path,
    script: str,
    *,
    fail_at: int | None = None,
) -> tuple[subprocess.CompletedProcess[str], list[LeanCall]]:
    temporary = tmp_path
    fake_bin = temporary / "bin"
    fake_bin.mkdir()
    call_log = temporary / "calls.nul"
    fake_python = fake_bin / "python3"
    pwd = "pwd -W" if os.name == "nt" else "pwd -P"
    fake_python.write_text(
        f"""#!/bin/bash
set -euo pipefail
count=0
if [[ -f "$LEAN_CALL_LOG.count" ]]; then
    read -r count < "$LEAN_CALL_LOG.count"
fi
count=$((count + 1))
printf '%s\\n' "$count" > "$LEAN_CALL_LOG.count"
# Shell arguments cannot contain NUL; empty strings and newlines remain distinct.
printf '%s\\0' "$({pwd})" "$#" "$@" >> "$LEAN_CALL_LOG"
if (( count == LEAN_FAIL_AT )); then
    exit 23
fi
""",
        encoding="utf-8",
        newline="\n",
    )
    fake_python.chmod(0o755)
    runner_temp = temporary / "runner"
    runner_temp.mkdir()
    environment = os.environ.copy()
    environment.update(
        {
            "LEAN_CALL_LOG": str(call_log),
            "LEAN_FAIL_AT": str(fail_at or 0),
            "PATH": f"{fake_bin}{os.pathsep}{environment['PATH']}",
            "RUNNER_TEMP": git_bash_path(runner_temp),
        }
    )
    # Execute the checked-in workflow under the test's controlled fake PATH.
    completed = subprocess.run(  # noqa: S603
        [bash_executable(), "-euo", "pipefail"],
        cwd=temporary,
        env=environment,
        input=script,
        check=False,
        capture_output=True,
        text=True,
        encoding="utf-8",
        # This harness deadline is independent of the real per-command CI guard.
        timeout=120 if os.name == "nt" else 10,
    )
    calls = lean_calls(call_log)
    expected_cwd = str(temporary.resolve())
    assert all(call["cwd"] == expected_cwd for call in calls)
    return completed, calls


@given(st.lists(st.text(alphabet="abc XYZ012'\"\\\n\t日本語", max_size=20), max_size=5))
@example(["", "space here", "quote'\"", "line\nbreak", "日本語"])
@settings(max_examples=10, deadline=None)
def test_workflow_recorder_preserves_arguments(arguments: list[str]) -> None:
    with TemporaryDirectory(prefix="hoimin workflow 日本語 ") as temporary:
        directory = Path(temporary)
        script = shlex.join(["python3", *arguments])

        completed, calls = lean_gate_invocations(directory, script)

        assert completed.returncode == 0, completed.stderr
        assert calls == [{"argv": arguments, "cwd": str(directory.resolve())}]


@pytest.mark.parametrize("filename", ["ci.yml", "non-linux-ci.yml"])
def test_rust_workspace_suite_is_not_repeated(filename: str) -> None:
    document = workflow_document(
        (ROOT / ".github" / "workflows" / filename).read_text(encoding="utf-8")
    )

    commands = [
        string(step.get("run", ""))
        for step in job_steps(workflow_jobs(document)["rust"])
    ]

    assert commands.count("cargo test --workspace") == 1
    assert "cargo test -p hoimin-cli --test run_e2e" not in commands


def lean_module_sources() -> dict[str, Path]:
    sources = [LEAN_ORACLE / f"{name}.lean" for name in LEAN_LIBRARIES]
    for name in LEAN_LIBRARIES:
        library = LEAN_ORACLE / name
        sources.extend(library.glob("*.lean"))
        sources.extend((library / "Cli").glob("*.lean"))
    return {
        ".".join(source.relative_to(LEAN_ORACLE).with_suffix("").parts): source
        for source in sources
    }


def test_lean_package_layout_and_namespaces() -> None:
    sources = lean_module_sources()
    lakefile = mapping(tomllib.loads(LEAN_LAKEFILE.read_text(encoding="utf-8")))
    assert lakefile["defaultTargets"] == list(LEAN_LIBRARIES)
    assert [mapping(item)["name"] for item in sequence(lakefile["lean_lib"])] == list(
        LEAN_LIBRARIES
    )
    assert set(LEAN_ORACLE.glob("*.lean")) == {sources[name] for name in LEAN_LIBRARIES}
    roots = [string(mapping(item)["root"]) for item in sequence(lakefile["lean_exe"])]
    assert sorted(roots) == sorted(m for m in sources if ".Cli." in m)


@pytest.mark.parametrize("name", LEAN_LIBRARIES)
def test_lean_library_boundaries(name: str) -> None:
    library = LEAN_ORACLE / name
    aggregate = LEAN_ORACLE / f"{name}.lean"
    checks = set((library / "Checks").glob("*.lean"))
    modules = set(library.rglob("*.lean"))
    assert (
        modules
        == {p for p in lean_module_sources().values() if p.is_relative_to(library)}
        | checks
    )
    for source in modules | {aggregate}:
        code = source.read_text(encoding="utf-8")
        if source != aggregate:
            assert re.search(rf"(?m)^namespace {name}(?:\.|$)", code), source
        if name == "HoiminOracle":
            assert not re.search(r"(?m)^import ReleaseOracle\b", code), source
        if source == aggregate or source.parent == library:
            assert not re.search(r"(?m)^import \w+\.(Cli|Checks)\b", code), source


def trigger_events(workflow: str) -> set[str]:
    start = workflow.index("on:\n") + len("on:\n")
    end = workflow.index("\npermissions:", start)
    return set(re.findall(r"^  ([a-z_]+):", workflow[start:end], re.MULTILINE))


def job_event_conditions(workflow: str) -> set[str]:
    events: set[str] = set()
    jobs = workflow[workflow.index("jobs:\n") + len("jobs:\n") :]
    for job_name in re.findall(r"^  ([a-z0-9-]+):\n", jobs, re.MULTILINE):
        block = job_block(workflow, job_name)
        lines = block.splitlines()
        for index, line in enumerate(lines):
            if not line.startswith("    if:"):
                continue
            expression = line.partition("if:")[2].strip()
            if expression in {"|", "|-", ">", ">-"}:
                continuation = []
                for candidate in lines[index + 1 :]:
                    if candidate and len(candidate) - len(candidate.lstrip()) <= len(
                        "    "
                    ):
                        break
                    continuation.append(candidate.strip())
                expression = " ".join(continuation)
            events.update(
                match[1]
                for match in re.findall(
                    r"github\.event_name\s*==\s*(['\"])([^'\"]+)\1",
                    expression,
                )
            )
    return events


def workflow_contract(workflow: str) -> dict[object, object]:
    """Check immutable action pins, then compare behavior independently of SHA."""
    decoded = workflow_document(workflow)
    for job in workflow_jobs(decoded).values():
        for step in job_steps(job):
            if "uses" not in step:
                continue
            reference = step["uses"]
            match = (
                re.fullmatch(
                    r"([A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)+)@[0-9a-fA-F]{40}",
                    reference,
                )
                if isinstance(reference, str)
                else None
            )
            assert match is not None, (
                f"action must use a full commit SHA: {reference!r}"
            )
            step["uses"] = match[1]
    return decoded


def assert_standalone_build(job: dict[str, object], target: str, platform: str) -> None:
    native = named_step(job, "Build standalone executable")
    assert native["run"] == (
        "cargo build --release --locked --no-default-features --bin hoimin "
        f"--target {target} --target-dir target/standalone"
    )
    executable = f"target/standalone/{target}/release/hoimin"
    if platform.startswith("windows"):
        executable += ".exe"
    verify = named_step(job, "Verify standalone executable")
    assert mapping(verify["env"])["BINARY"] == executable
    package = named_step(job, "Package verified binaries and wheels")
    assert f"--binary {executable}" in string(package["run"])


def assert_wheel_build(job: dict[str, object], target: str, platform: str) -> str:
    build = named_step(job, "Build wheel")
    assert set(build) == {"name", "env", "shell", "run"}
    assert build["shell"] == "bash"
    assert set(mapping(build["env"])) == (
        {"MATURIN_VERSION", "MATURIN_IMAGE"}
        if platform == "linux-x86_64"
        else {"MATURIN_VERSION"}
    )
    version = mapping(build["env"])["MATURIN_VERSION"]
    assert isinstance(version, str)
    assert re.fullmatch(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)", version)
    command = string(build["run"])
    if platform == "linux-x86_64":
        image = mapping(build["env"])["MATURIN_IMAGE"]
        assert isinstance(image, str)
        assert re.fullmatch(
            rf"ghcr\.io/pyo3/maturin:v{re.escape(version)}@sha256:[0-9a-f]{{64}}", image
        )
        expected = (
            "python_root=$(python -c 'import sys; print(sys.base_prefix)')\n"
            'docker run --rm --volume "$PWD:/io" --workdir /io '
            '--volume "$python_root:/opt/hoimin-python:ro" '
            "--env CARGO_TARGET_DIR=/tmp/hoimin-wheel-target "
            '--entrypoint /bin/bash "$MATURIN_IMAGE" -euc '
            '\'export PATH="/opt/hoimin-python/bin:$PATH"\n'
            "maturin build --release --locked --compatibility manylinux2014 "
            f"--no-default-features --target {target} --out target/wheels\n"
            "cargo install cargo-cyclonedx --version 0.5.10 --locked "
            "--root /tmp/sbom-tools\n"
            'export PATH="/tmp/sbom-tools/bin:$PATH"\n'
            f"python3 tools/capture_sbom.py --target {target} "
            "--output target/sbom/wheel.json'\n"
            'sudo chown -R "$(id -u):$(id -g)" target/sbom\n'
            'sudo chown -R "$(id -u):$(id -g)" target/wheels\n'
            'docker image rm "$MATURIN_IMAGE"\n'
            "df -h . /tmp"
        )
    else:
        expected = (
            'uvx --from "maturin==$MATURIN_VERSION" maturin build '
            "--release --locked --compatibility pypi --no-default-features "
            f"--target {target}"
        )
    actual_tokens = shlex.split(command.replace("\\\n", ""), comments=True)
    expected_tokens = shlex.split(expected)
    if platform == "linux-x86_64":
        script_index = expected_tokens.index("-euc") + 1
        actual_tokens[script_index] = shlex.join(
            shlex.split(actual_tokens[script_index])
        )
        expected_tokens[script_index] = shlex.join(
            shlex.split(expected_tokens[script_index])
        )
    assert actual_tokens == expected_tokens
    return version


def assert_github_release(workflow: str) -> None:
    decoded = workflow_contract(workflow)
    assert set(decoded) == {"name", True, "permissions", "concurrency", "env", "jobs"}
    assert decoded["permissions"] == {"contents": "read"}
    assert decoded[True] == {
        "pull_request": {"branches": ["main"]},
        "push": {"branches": ["main"]},
        "workflow_dispatch": {
            "inputs": {
                "pypi_tag": {
                    "description": (
                        "Existing release tag for PyPI recovery "
                        "(empty for build preview)"
                    ),
                    "type": "string",
                    "default": "",
                },
                "pypi_commit": {
                    "description": (
                        "Expected full release commit SHA "
                        "(optional for manual recovery)"
                    ),
                    "type": "string",
                    "default": "",
                },
                "pypi_manifest_sha256": {
                    "description": (
                        "Expected SHA-256 of the published SHA256SUMS "
                        "(optional for manual recovery)"
                    ),
                    "type": "string",
                    "default": "",
                },
                "pypi_production": {
                    "description": "Publish to PyPI after TestPyPI verification",
                    "type": "boolean",
                    "default": False,
                },
            },
        },
    }
    assert decoded["concurrency"] == {
        "group": (
            "release-${{ github.event_name }}-"
            "${{ github.event_name == 'pull_request' && "
            "github.event.pull_request.number || "
            "github.event_name == 'push' && github.sha || github.run_id }}"
        ),
        "cancel-in-progress": "${{ github.event_name == 'pull_request' }}",
    }
    jobs = workflow_jobs(decoded)
    assert set(jobs) == {
        "changes",
        "linux-cgroup-v2-hard",
        "merged-commit",
        "reserve",
        "prepare",
        "windows-wheel",
        "linux-wheel",
        "macos-wheel",
        "validate",
        "archive-smoke",
        "linux-abi",
        "attest",
        "publish",
        "pypi-prepare",
        "dispatch-pypi",
        "testpypi-inspect",
        "testpypi-publish",
        "testpypi",
        "pypi-inspect",
        "pypi-publish",
        "pypi",
    }
    # GitHub Releases does not need PyPI credentials or publishing commands.
    assert "secrets" not in workflow
    assert_release_entry_gates(jobs)
    assert_release_provenance(jobs)
    assert "uv publish" not in workflow
    maturin_versions = set()
    for name, runner, target, platform in (
        ("windows-wheel", "windows-latest", "x86_64-pc-windows-msvc", "windows-x86_64"),
        ("linux-wheel", "ubuntu-22.04", "x86_64-unknown-linux-gnu", "linux-x86_64"),
        ("macos-wheel", "macos-26", "aarch64-apple-darwin", "macos-aarch64"),
    ):
        job = jobs[name]
        assert set(job) == {
            "name",
            "if",
            "needs",
            "runs-on",
            "timeout-minutes",
            "steps",
            "outputs",
        }
        assert job["if"] == (
            "!cancelled() && needs.prepare.result == 'success' && "
            "needs.prepare.outputs.version != ''"
        )
        assert job["needs"] == "prepare"
        assert job["runs-on"] == runner
        assert job["outputs"] == {
            "artifact-id": "${{ steps.upload.outputs.artifact-id }}",
            "artifact-digest": "${{ steps.upload.outputs.artifact-digest }}",
        }
        steps = job_steps(job)
        assert_standalone_build(job, target, platform)
        assert [step["uses"] for step in steps if "uses" in step] == [
            CHECKOUT_ACTION,
            SETUP_UV_ACTION,
            UPLOAD_ARTIFACT_ACTION,
            UPLOAD_ARTIFACT_ACTION,
        ]
        checkout = steps[0]
        assert checkout["with"] == {
            "ref": "${{ needs.prepare.outputs.commit }}",
            "persist-credentials": False,
        }
        maturin_versions.add(assert_wheel_build(job, target, platform))
        build = named_step(job, "Build wheel")
        smoke = next(step for step in steps if step.get("run") == WHEEL_SMOKE_COMMAND)
        assert smoke == {
            "run": WHEEL_SMOKE_COMMAND,
            "env": {"HOIMIN_SMOKE_REPORT": "wheel-smoke.json"},
        }
        assert steps[steps.index(smoke) - 1] == {
            "run": "uv sync --frozen --no-install-project"
        }
        assert steps.index(build) < steps.index(smoke) < len(steps) - 1
        assert steps[-1] == {
            "uses": UPLOAD_ARTIFACT_ACTION,
            "id": "upload",
            "with": {
                "name": "release-" + platform + "-${{ github.run_attempt }}",
                "retention-days": "${{ github.event_name != 'push' && 7 || 0 }}",
                "path": "dist/*",
                "if-no-files-found": "error",
            },
        }
    assert len(maturin_versions) == 1
    prepare = jobs["prepare"]
    reserve = jobs["reserve"]
    publish = jobs["publish"]
    assert publish["permissions"] == {"contents": "write"}
    assert publish["needs"] == ["prepare", "validate", "attest"]
    validate = jobs["validate"]
    assert validate["if"] == (
        "!cancelled() && needs.prepare.result == 'success' && "
        "needs.windows-wheel.result == 'success' && "
        "needs.linux-wheel.result == 'success' && "
        "needs.macos-wheel.result == 'success' && needs.prepare.outputs.version != ''"
    )
    assert "permissions" not in validate
    assert validate["needs"] == [
        "prepare",
        "windows-wheel",
        "linux-wheel",
        "macos-wheel",
    ]
    assert publish["if"] == (
        "!cancelled() && needs.prepare.result == 'success' && "
        "needs.validate.result == 'success' && needs.attest.result == 'success' && "
        "needs.prepare.outputs.publish == 'true'"
    )
    assert all(
        "environment" not in job and "env" not in job
        for name, job in jobs.items()
        if name not in {"testpypi-publish", "pypi-publish"}
    )
    for job in (jobs["changes"], prepare, reserve, publish):
        assert set(job) <= {
            "name",
            "if",
            "needs",
            "runs-on",
            "permissions",
            "outputs",
            "steps",
            "timeout-minutes",
        }
        for step in job_steps(job):
            if "uses" in step:
                assert step["uses"] in {
                    CHECKOUT_ACTION,
                    "actions/download-artifact",
                    SETUP_UV_ACTION,
                }


def assert_release_entry_gates(jobs: dict[str, dict[str, object]]) -> None:
    preview = jobs["changes"]
    assert preview["if"] == (
        "github.event_name == 'push' || github.event_name == 'pull_request' || "
        "(github.event_name == 'workflow_dispatch' && inputs.pypi_tag == '')"
    )
    prepare = jobs["prepare"]
    assert "permissions" not in prepare
    assert prepare["needs"] == ["changes", "reserve"]
    assert " ".join(string(prepare["if"]).split()) == (
        "always() && !cancelled() && "
        "((github.event_name != 'push' && needs.changes.result == 'success' && "
        "needs.changes.outputs.distribution == 'true') || "
        "(needs.reserve.result == 'success' && needs.reserve.outputs.tag != ''))"
    )
    merged = jobs["merged-commit"]
    assert merged["permissions"] == {"pull-requests": "read"}
    assert "needs" not in merged
    assert merged["outputs"] == {"eligible": "${{ steps.merge.outputs.eligible }}"}
    assert named_step(merged, "Match merged pull request")["env"] == {
        "GH_TOKEN": "${{ github.token }}",
        "GH_REPO": "${{ github.repository }}",
        "COMMIT": "${{ github.sha }}",
    }
    reserve = jobs["reserve"]
    assert reserve["permissions"] == {"contents": "write"}
    assert reserve["needs"] == ["changes", "merged-commit", "linux-cgroup-v2-hard"]
    assert reserve["if"] == (
        "!cancelled() && needs.changes.result == 'success' && "
        "needs.merged-commit.result == 'success' && "
        "needs.merged-commit.outputs.eligible == 'true' && "
        "((needs.changes.outputs.cgroup == 'false' && "
        "needs.linux-cgroup-v2-hard.result == 'skipped') || "
        "(needs.changes.outputs.cgroup == 'true' && "
        "needs.linux-cgroup-v2-hard.result == 'success'))"
    )
    assert named_step(reserve, "Reserve release tag")["env"] == {
        "COMMIT": "${{ github.sha }}"
    }
    assert mapping(job_steps(reserve)[0]["with"]) == {
        "ref": "${{ github.sha }}",
        "fetch-depth": 0,
        "persist-credentials": True,
    }
    dispatch = jobs["dispatch-pypi"]
    assert dispatch["needs"] == ["prepare", "publish"]
    assert dispatch["permissions"] == {"actions": "write"}
    assert dispatch["if"] == (
        "!cancelled() && github.repository == 'HayaoSuzuki/hoimin' && "
        "github.ref == 'refs/heads/main' && github.event_name == 'push' && "
        "needs.publish.result == 'success' && vars.PYPI_AUTO_PUBLISH == 'true'"
    )
    send = named_step(dispatch, "Dispatch publication on main")
    assert mapping(send["env"])["COMMIT"] == "${{ needs.prepare.outputs.commit }}"
    assert (
        mapping(send["env"])["MANIFEST_SHA256"]
        == "${{ needs.publish.outputs.manifest-sha256 }}"
    )
    dispatch_command = " ".join(string(send["run"]).replace("\\\n", " ").split())
    assert dispatch_command.endswith(
        'gh workflow run release.yml --ref main -f pypi_tag="$TAG" '
        '-f pypi_commit="$COMMIT" '
        '-f pypi_manifest_sha256="$MANIFEST_SHA256" -f pypi_production=true'
    )


def assert_release_provenance(jobs: dict[str, dict[str, object]]) -> None:
    for smoke_job in (jobs["archive-smoke"], jobs["linux-abi"]):
        assert smoke_job["needs"] == ["prepare", "validate"]
        assert smoke_job["if"] == (
            "!cancelled() && needs.prepare.result == 'success' && "
            "needs.validate.result == 'success'"
        )
        download = next(
            step
            for step in job_steps(smoke_job)
            if step.get("uses") == "actions/download-artifact"
        )
        assert download["with"] == VERIFIED_RELEASE_DOWNLOAD
        check = named_step(smoke_job, "Verify unchanged release assets")
        assert (
            ' --verify --expected-manifest-sha256 "$VALIDATED_MANIFEST_SHA256"'
            in string(check["run"])
        )
    attest = jobs["attest"]
    assert jobs["publish"]["needs"] == ["prepare", "validate", "attest"]
    assert attest["needs"] == ["prepare", "validate", "archive-smoke", "linux-abi"]
    assert attest["permissions"] == {
        "contents": "read",
        "id-token": "write",
        "attestations": "write",
    }
    assert attest["if"] == (
        "!cancelled() && needs.prepare.result == 'success' && "
        "needs.validate.result == 'success' && "
        "needs.archive-smoke.result == 'success' && "
        "needs.linux-abi.result == 'success' && "
        "needs.prepare.outputs.publish == 'true'"
    )
    for name, job in jobs.items():
        if name not in {"attest", "testpypi-publish", "pypi-publish"}:
            assert "id-token" not in mapping(job.get("permissions", {}))
        if name not in {"attest", "pypi-prepare"}:
            assert "attestations" not in mapping(job.get("permissions", {}))
    for job in (attest, jobs["publish"]):
        download = next(
            step
            for step in job_steps(job)
            if step.get("uses") == "actions/download-artifact"
        )
        assert download["with"] == VERIFIED_RELEASE_DOWNLOAD
        check = named_step(job, "Verify unchanged release assets")
        commit_check = (
            '--commit "$COMMIT" --verify '
            '--expected-manifest-sha256 "$VALIDATED_MANIFEST_SHA256"'
        )
        if job is attest:
            assert check["id"] == "verified_assets"
            assert string(check["run"]).endswith(
                f'{commit_check} --print-attestation-inputs >> "$GITHUB_OUTPUT"'
            )
        else:
            assert string(check["run"]).endswith(
                f"{commit_check} --print-manifest > verified-release.SHA256SUMS"
            )
    publish_step = named_step(jobs["publish"], "Publish complete release")
    assert publish_step["id"] == "publish"
    assert jobs["publish"]["outputs"] == {
        "manifest-sha256": "${{ steps.publish.outputs.manifest-sha256 }}"
    }
    publish = string(publish_step["run"])
    select_uploads = (
        "python tools/release_draft.py verified-release.SHA256SUMS"
        " --plan-upload release-assets.json"
    )
    upload = 'gh api --method POST "https://uploads.github.com/$release_endpoint/assets?name=$name"'
    list_assets = 'gh api --paginate --slurp "$1/assets"'
    check_remote_assets = (
        "python tools/release_draft.py verified-release.SHA256SUMS"
        " --listing release-assets.json"
    )
    verify_remote_assets = 'verify_remote_assets "$release_endpoint"'
    read_remote_assets = 'read_remote_assets "$release_endpoint"'
    publish_draft = 'gh api --method PATCH "$release_endpoint"'
    read_publication = 'gh api "$release_endpoint" > published-release.json'
    confirm_publish = 'published-release.json --verify-published "$release_id" "$TAG"'
    assert publish.index(list_assets) < publish.index(check_remote_assets)
    assert publish.index(read_publication) < publish.index(confirm_publish)
    assert (
        publish.index(read_remote_assets)
        < publish.index(select_uploads)
        < publish.index('replacement=$(verify_replacement_target "$name" "$asset_id")')
        < publish.index(
            'gh api --method DELETE "repos/$GH_REPO/releases/assets/$asset_id"'
        )
        < publish.index(upload)
        < publish.index(verify_remote_assets, publish.index(upload))
        < publish.rindex("verify_draft --verified-manifest verified-release.SHA256SUMS")
        < publish.index(publish_draft)
        < publish.index("if ! verify_publication; then")
        < publish.rindex("confirm_published_assets")
    )
    assert_attestation_subjects(attest)


def test_release_smoke_snapshots_require_the_validation_manifest() -> None:
    jobs = workflow_jobs(
        workflow_contract(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
    )
    archive = named_step(
        jobs["archive-smoke"], "Run packaged executable outside checkout"
    )
    abi = named_step(jobs["linux-abi"], "Check wheel ABI and execute at glibc floor")
    expected = "${{ needs.validate.outputs.manifest-sha256 }}"
    assert mapping(archive["env"])["VALIDATED_MANIFEST_SHA256"] == expected
    assert mapping(abi["env"])["VALIDATED_MANIFEST_SHA256"] == expected
    command = string(abi["run"])
    assert '--env VALIDATED_MANIFEST_SHA256="$VALIDATED_MANIFEST_SHA256"' in command
    assert "--env HOIMIN_WHEEL_ABI_REPORT=/evidence/wheel-abi.txt" in command
    assert '--volume "$python_root:/opt/hoimin-python:ro"' in command
    assert "--env PATH=/opt/hoimin-python/bin:" in command
    assert "python tests/wheel_smoke.py" in command


def assert_attestation_subjects(attest: dict[str, object]) -> None:
    signing_steps = [
        step["with"]
        for step in job_steps(attest)
        if step.get("uses") == "actions/attest"
    ]
    outputs = "steps.verified_assets.outputs"
    subject_checksums = f"${{{{ {outputs}.subject-checksums }}}}"
    assert signing_steps == [
        {"subject-checksums": subject_checksums},
        *(
            {
                "subject-name": f"${{{{ {outputs}.{platform}-name }}}}",
                "subject-digest": f"${{{{ {outputs}.{platform}-digest }}}}",
            }
            for platform in ("windows-x86_64", "linux-x86_64", "macos-aarch64")
        ),
    ]
    identity = string(
        named_step(attest, "Record source and workflow identities")["run"]
    )
    assert 'test "$(git rev-parse HEAD)" = "$COMMIT"' in identity
    assert 'test "$SOURCE_SHA" = "$COMMIT"' in identity
    verification = named_step(attest, "Verify provenance and rejection policies")
    command = string(verification["run"])
    assert 'sha256sum -c - <<< "$SUBJECT_CHECKSUMS"' in command
    assert 'done <<< "$SUBJECT_CHECKSUMS"' in command
    for flag in (
        "--repo",
        "--signer-workflow",
        "--source-digest",
        "--signer-digest",
        "--deny-self-hosted-runners",
        "--bundle",
    ):
        assert flag in command
    assert verification["env"] == {
        "GH_TOKEN": "${{ github.token }}",
        "GH_REPO": "${{ github.repository }}",
        "BUNDLE": "${{ steps.provenance.outputs.bundle-path }}",
        "SUBJECT_CHECKSUMS": subject_checksums,
        "SOURCE_SHA": "${{ github.sha }}",
        "WORKFLOW_SHA": "${{ github.workflow_sha }}",
    }
    assert "unexpectedly accepted" in command


def test_release_rechecks_inventory_after_create_before_inspecting_assets() -> None:
    jobs = workflow_jobs(
        workflow_contract(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
    )
    publish = string(named_step(jobs["publish"], "Publish complete release")["run"])
    find_release = "state=$(find_release)"
    create_draft = 'gh release create "$TAG" --verify-tag --draft'
    read_remote_assets = 'read_remote_assets "$release_endpoint"'
    assert publish.index(find_release) < publish.index(create_draft)
    assert publish.index(create_draft) < publish.rindex(find_release)
    assert publish.rindex(find_release) < publish.index(read_remote_assets)


def test_release_provenance_rejects_preview_write() -> None:
    document = workflow_contract(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
    jobs = workflow_jobs(document)
    attest = jobs["attest"]
    attest["if"] = "always()"

    with pytest.raises(AssertionError):
        assert_release_provenance(jobs)


def test_release_provenance_rejects_missing_checksum_subject() -> None:
    document = workflow_contract(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
    jobs = workflow_jobs(document)
    attest = jobs["attest"]
    action = next(
        step for step in job_steps(attest) if step.get("uses") == "actions/attest"
    )
    action["with"] = {"subject-checksums": "dist/SHA256SUMS"}

    with pytest.raises(AssertionError):
        assert_release_provenance(jobs)


def test_release_provenance_rejects_rebuild_checksums() -> None:
    document = workflow_contract(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
    jobs = workflow_jobs(document)
    check = named_step(jobs["publish"], "Verify unchanged release assets")
    check["run"] = string(check["run"]).replace(" --verify", "")

    with pytest.raises(AssertionError):
        assert_release_provenance(jobs)


def test_release_provenance_rejects_different_artifact() -> None:
    document = workflow_contract(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
    jobs = workflow_jobs(document)
    attest = jobs["attest"]
    download = next(
        step
        for step in job_steps(attest)
        if step.get("uses") == "actions/download-artifact"
    )
    download["with"] = {"pattern": "release-*", "path": "dist"}

    with pytest.raises(AssertionError):
        assert_release_provenance(jobs)


def test_release_provenance_rejects_missing_source_gate() -> None:
    document = workflow_contract(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
    jobs = workflow_jobs(document)
    attest = jobs["attest"]
    identity = named_step(attest, "Record source and workflow identities")
    identity["run"] = string(identity["run"]).replace(
        'test "$SOURCE_SHA" = "$COMMIT"', "true"
    )

    with pytest.raises(AssertionError):
        assert_release_provenance(jobs)


@pytest.mark.parametrize(
    ("workflow", "status"),
    [
        pytest.param("release.yml", 0, id="trusted-release-workflow"),
        pytest.param("ci.yml", 1, id="ci-caller-cannot-sign-release"),
    ],
)
def test_release_provenance_checks_the_pypi_build_config_identity(
    tmp_path: Path, workflow: str, status: int
) -> None:
    document = workflow_contract(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
    identity = named_step(
        workflow_jobs(document)["attest"], "Record source and workflow identities"
    )
    commit = "a" * 40
    repo = "HayaoSuzuki/hoimin"
    environment = {
        **os.environ,
        "COMMIT": commit,
        "SOURCE_SHA": commit,
        "VERSION": "0.16.4",
        "WORKFLOW_SHA": commit,
        "WORKFLOW_REF": f"{repo}/.github/workflows/{workflow}@refs/heads/main",
        "GH_REPO": repo,
        "GITHUB_STEP_SUMMARY": git_bash_path(tmp_path / "summary"),
    }

    completed = subprocess.run(  # noqa: S603 -- controlled workflow and fake git
        [bash_executable(), "-e", "-o", "pipefail"],
        input='git() { printf "%s\\n" "$COMMIT"; }\n' + string(identity["run"]),
        cwd=tmp_path,
        env=environment,
        capture_output=True,
        text=True,
        check=False,
        timeout=10,
    )

    assert completed.returncode == status, completed.stderr
    assert (tmp_path / "provenance/identity.txt").is_file() is (status == 0)


def test_release_provenance_rejects_missing_signature_policy() -> None:
    document = workflow_contract(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
    jobs = workflow_jobs(document)
    attest = jobs["attest"]
    verification = named_step(attest, "Verify provenance and rejection policies")
    verification["run"] = string(verification["run"]).replace(
        '--signer-digest "$WORKFLOW_SHA"', ""
    )

    with pytest.raises(AssertionError):
        assert_release_provenance(jobs)


def test_release_provenance_rejects_smoke_unverified_bytes() -> None:
    document = workflow_contract(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
    jobs = workflow_jobs(document)
    download = next(
        step
        for step in job_steps(jobs["archive-smoke"])
        if step.get("uses") == "actions/download-artifact"
    )
    download["with"] = {"pattern": "release-*", "path": "dist"}

    with pytest.raises(AssertionError):
        assert_release_provenance(jobs)


def test_release_provenance_rejects_attest_without_archive_smoke() -> None:
    document = workflow_contract(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
    jobs = workflow_jobs(document)
    attest = jobs["attest"]
    dependency = "archive-smoke"
    attest["needs"] = ["prepare", "validate"]
    attest["if"] = string(attest["if"]).replace(
        f"needs.{dependency}.result == 'success' && ", ""
    )

    with pytest.raises(AssertionError):
        assert_release_provenance(jobs)


def test_release_provenance_rejects_attest_without_linux_abi() -> None:
    document = workflow_contract(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
    jobs = workflow_jobs(document)
    attest = jobs["attest"]
    dependency = "linux-abi"
    attest["needs"] = ["prepare", "validate"]
    attest["if"] = string(attest["if"]).replace(
        f"needs.{dependency}.result == 'success' && ", ""
    )

    with pytest.raises(AssertionError):
        assert_release_provenance(jobs)


def test_release_provenance_rejects_publish_without_attest() -> None:
    document = workflow_contract(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
    jobs = workflow_jobs(document)
    jobs["publish"]["needs"] = ["prepare", "validate"]

    with pytest.raises(AssertionError):
        assert_release_provenance(jobs)


def assert_repository_rust_toolchain(toolchain: dict[str, object]) -> None:
    assert set(toolchain) == {"toolchain"}
    declaration = mapping(toolchain["toolchain"])
    assert set(declaration) == {"channel", "profile", "components"}
    # The manifest owns the version; this contract checks reproducible pinning.
    assert (
        re.search(
            r"\A(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\Z",
            string(declaration["channel"]),
        )
        is not None
    )
    assert declaration["profile"] == "minimal"
    assert sorted(string_list(declaration["components"])) == sorted(
        ["clippy", "rustfmt"]
    )


def run_provenance_verification(
    tmp_path: Path, mode: str
) -> tuple[subprocess.CompletedProcess[str], list[str], bytes]:
    document = workflow_document(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
    step = named_step(
        workflow_jobs(document)["attest"], "Verify provenance and rejection policies"
    )
    dist = tmp_path / "dist"
    dist.mkdir()
    for index in range(12):
        (dist / f"asset-{index}").write_bytes(b"asset")
    (dist / "SHA256SUMS").write_bytes(b"checksums\n")
    (tmp_path / "provenance").mkdir()
    (tmp_path / "bundle.json").write_bytes(b"fixture bundle")
    environment = os.environ.copy()
    environment.update(
        {
            "BUNDLE": git_bash_path(tmp_path / "bundle.json"),
            "RUNNER_TEMP": git_bash_path(tmp_path),
            "SUBJECT_CHECKSUMS": "\n".join(
                f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.name}"
                for path in sorted(dist.iterdir())
            ),
            "GH_REPO": "HayaoSuzuki/hoimin",
            "SOURCE_SHA": "a" * 40,
            "WORKFLOW_SHA": "b" * 40,
            "MODE": mode,
        }
    )
    # This double checks shell control flow, not cryptographic verification.
    double = """\
gh() {
  printf '%s\\n' "$*" >> calls.txt
  case "$*" in
    *modified-checksums*) test "$MODE" = modified; return ;;
    *'--repo actions/attest'*) test "$MODE" = repository; return ;;
    *'--source-digest 0000000000000000000000000000000000000000'*)
      test "$MODE" = source; return ;;
    *) test "$MODE" != baseline-fails; return ;;
  esac
}
"""

    result = subprocess.run(  # noqa: S603 -- trusted repository script, fake gh, no network
        [bash_executable(), "-e", "-o", "pipefail"],
        input=double + string(step["run"]),
        cwd=tmp_path,
        env=environment,
        capture_output=True,
        text=True,
        check=False,
        timeout=30,
    )

    calls = (tmp_path / "calls.txt").read_text().splitlines()
    bundle = (tmp_path / "provenance/bundle.json").read_bytes()
    return result, calls, bundle


def test_provenance_shell_accepts_valid_verification(tmp_path: Path) -> None:
    result, calls, bundle = run_provenance_verification(tmp_path, "valid")

    assert result.returncode == 0, result.stderr
    assert len([call for call in calls if "--format json" in call]) == 13
    assert bundle == b"fixture bundle"


def test_provenance_shell_stops_after_baseline_failure(tmp_path: Path) -> None:
    result, calls, bundle = run_provenance_verification(tmp_path, "baseline-fails")

    assert result.returncode != 0, result.stderr
    assert len(calls) == 1
    assert bundle == b"fixture bundle"


@pytest.mark.parametrize("mode", ["modified", "repository", "source"])
def test_provenance_shell_rejects_unexpected_acceptance(
    tmp_path: Path, mode: str
) -> None:
    result, calls, bundle = run_provenance_verification(tmp_path, mode)

    assert result.returncode != 0, result.stderr
    assert len([call for call in calls if "--format json" in call]) == 13
    assert "unexpectedly accepted" in result.stdout
    assert bundle == b"fixture bundle"


def test_provenance_evidence_is_not_collected_as_a_platform_build() -> None:
    document = workflow_contract(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
    jobs = workflow_jobs(document)
    assert [
        step["with"]
        for step in job_steps(jobs["validate"])
        if step.get("uses") == "actions/download-artifact"
    ] == [
        {
            "artifact-ids": (
                f"${{{{ needs.{job}.outputs.artifact-id || 'missing-artifact-id' }}}}"
            ),
            "path": f"release-archives/{platform}",
            "skip-decompress": True,
        }
        for job, platform in (
            ("windows-wheel", "windows-x86_64"),
            ("linux-wheel", "linux-x86_64"),
            ("macos-wheel", "macos-aarch64"),
        )
    ]


def workflow_paths() -> list[Path]:
    paths = sorted(
        path
        for path in (ROOT / ".github" / "workflows").iterdir()
        if path.suffix in {".yml", ".yaml"}
    )
    assert paths
    return paths


# Workflow Action Pin contracts.
@pytest.mark.parametrize("path", workflow_paths(), ids=lambda path: path.name)
def test_every_workflow_uses_known_actions_with_full_commit_pins(path: Path) -> None:
    allowed = {
        CHECKOUT_ACTION,
        SETUP_UV_ACTION,
        LEAN_CACHE_ACTION,
        CACHE_RESTORE_ACTION,
        CACHE_SAVE_ACTION,
        UPLOAD_ARTIFACT_ACTION,
        "actions/download-artifact",
        "actions/setup-node",
        "actions/setup-java",
        "actions/upload-pages-artifact",
        "actions/deploy-pages",
        "actions/attest",
        "pypa/gh-action-pypi-publish",
    }
    decoded = workflow_contract(path.read_text(encoding="utf-8"))
    assert decoded["env"] == {"UV_MANAGED_PYTHON": "1"}
    for job in workflow_jobs(decoded).values():
        for step in job_steps(job):
            if step.get("uses") == SETUP_UV_ACTION:
                settings = mapping(step["with"])
                assert settings["activate-environment"] is True
                assert settings["python-version"] in {
                    "3.14",
                    "3.15",
                    "${{ matrix.python }}",
                }
    actions = [
        step["uses"]
        for job in workflow_jobs(decoded).values()
        for step in job_steps(job)
        if "uses" in step
    ]

    assert actions
    assert set(actions) <= allowed


def test_scheduled_fuzz_runs_daily_with_selectable_per_target_time() -> None:
    assert FUZZ_WORKFLOW.exists(), "scheduled fuzz workflow is missing"
    workflow = workflow_contract(FUZZ_WORKFLOW.read_text(encoding="utf-8"))

    assert workflow[True] == {
        "schedule": [{"cron": "17 18 * * *"}],
        "workflow_dispatch": {
            "inputs": {
                "seconds": {
                    "description": "Fuzzing seconds per target",
                    "type": "choice",
                    "options": ["30", "60", "300"],
                    "default": "60",
                }
            }
        },
    }
    assert workflow["permissions"] == {"contents": "read"}
    assert workflow["concurrency"] == {
        "group": "fuzz-${{ github.ref }}",
        "cancel-in-progress": False,
    }

    job = workflow_jobs(workflow)["fuzz"]

    assert job["runs-on"] == "ubuntu-latest"
    assert job["timeout-minutes"] == 60
    restore = named_step(job, "Restore discovered corpus")
    save = named_step(job, "Save discovered corpus")
    artifacts = named_step(job, "Preserve fuzz diagnostics")

    assert restore["uses"] == CACHE_RESTORE_ACTION
    assert save["uses"] == CACHE_SAVE_ACTION
    assert save["if"] == "always()"
    cache_key = (
        "fuzz-corpus-v1-${{ runner.os }}-${{ github.ref_name }}-"
        "${{ github.run_id }}-${{ github.run_attempt }}"
    )
    restore_inputs = mapping(restore["with"])
    save_inputs = mapping(save["with"])

    assert restore_inputs == {
        "path": "fuzz/corpus",
        "key": cache_key,
        "restore-keys": ("fuzz-corpus-v1-${{ runner.os }}-${{ github.ref_name }}-\n"),
    }
    assert save_inputs == {"path": "fuzz/corpus", "key": cache_key}
    assert artifacts["uses"] == UPLOAD_ARTIFACT_ACTION
    assert artifacts["if"] == "always()"
    artifact_inputs = mapping(artifacts["with"])

    assert string(artifact_inputs["path"]).splitlines() == [
        "${{ runner.temp }}/fuzz-report",
        "fuzz/artifacts",
    ]
    assert artifact_inputs["if-no-files-found"] == "ignore"
    assert artifact_inputs["retention-days"] == 14
    assert "+ 3300" in string(
        named_step(job, "Start fuzz budget including setup")["run"]
    )
    assert (
        named_step(job, "Install pinned fuzz toolchain")["run"]
        == "rustup toolchain install nightly-2026-12-27 --profile minimal"
    )
    install = string(
        named_step(job, "Install cargo-fuzz within remaining budget")["run"]
    )

    assert "cargo +nightly-2026-12-27 install cargo-fuzz" in install
    assert "--version 0.13.2 --locked" in install
    command = string(named_step(job, "Fuzz all targets")["run"])

    assert '--seconds-per-target "$FUZZ_SECONDS"' in command
    assert named_step(job, "Fuzz all targets")["env"] == {
        "FUZZ_SECONDS": "${{ inputs.seconds || '60' }}"
    }


@pytest.mark.parametrize("commit", ["1" * 40, "abcdef0123" * 4, "ABCDEF0123" * 4])
def test_accepts_updated_pins_without_changing_release_contract(commit: str) -> None:
    workflow = RELEASE_WORKFLOW.read_text(encoding="utf-8")
    updated = re.sub(r"(?<=@)[0-9a-f]{40}", commit, workflow)

    assert updated != workflow
    assert_github_release(updated)


@pytest.mark.parametrize(
    ("original", "replacement"),
    [
        (CHECKOUT_ACTION, "attacker/checkout"),
        (SETUP_UV_ACTION, "astral-sh/setup-uv-fork"),
        (UPLOAD_ARTIFACT_ACTION, LEAN_CACHE_ACTION),
    ],
)
def test_rejects_different_actions_even_with_full_pins(
    original: str, replacement: str
) -> None:
    workflow = RELEASE_WORKFLOW.read_text(encoding="utf-8")
    changed = workflow.replace(original + "@", replacement + "@", 1)

    assert changed != workflow
    workflow_contract(changed)  # Pin syntax is valid; identity must fail.

    with pytest.raises(AssertionError):
        assert_github_release(changed)


@pytest.mark.parametrize(
    "reference",
    [
        "actions/checkout",
        "actions/checkout@v6",
        "actions/checkout@main",
        "actions/checkout@" + "1" * 39,
        "actions/checkout@" + "1" * 41,
        "actions/checkout@" + "g" * 40,
        "actions/checkout@" + "1" * 40 + "\n",
        "actions/checkout@" + "1" * 40 + "@main",
        "${{ inputs.action }}",
        "./local-action",
        None,
        True,
        ["actions/checkout"],
    ],
)
def test_rejects_unpinned_or_malformed_action_references(reference: object) -> None:
    workflow = yaml.safe_dump({"jobs": {"test": {"steps": [{"uses": reference}]}}})

    with pytest.raises(AssertionError, match="full commit SHA"):
        workflow_contract(workflow)


def test_normalizes_only_step_action_references() -> None:
    action = "actions/checkout@" + "1" * 40
    document = {
        "jobs": {
            "test": {
                "steps": [
                    {"uses": action, "with": {"ref": action}},
                    {"run": "echo " + action, "env": {"USES": action}},
                ]
            }
        }
    }
    observed = workflow_contract(yaml.safe_dump(document))
    document["jobs"]["test"]["steps"][0]["uses"] = CHECKOUT_ACTION

    assert observed == document


# Repository Rust Toolchain contracts.
def test_repository_toolchain_is_exact_and_complete() -> None:
    toolchain = mapping(tomllib.loads(RUST_TOOLCHAIN.read_text(encoding="utf-8")))
    assert_repository_rust_toolchain(toolchain)


@pytest.mark.parametrize("channel", ["1.98.0", "1.98.1", "1.98.10", "1.99.0", "2.0.0"])
def test_accepts_updated_exact_stable_versions(channel: str) -> None:
    toolchain = mapping(tomllib.loads(RUST_TOOLCHAIN.read_text(encoding="utf-8")))
    mapping(toolchain["toolchain"])["channel"] = channel
    assert_repository_rust_toolchain(toolchain)


@pytest.mark.parametrize(
    "channel",
    [
        "stable",
        "beta",
        "nightly",
        "nightly-2026-12-27",
        "1",
        "1.98",
        "1.98.*",
        "1.98.1-beta.1",
        "1.98.1+build",
        "v1.98.1",
        "1.98.1-x86_64-unknown-linux-gnu",
        "01.98.1",
        "1.098.1",
        "1.98.01",
        " 1.98.1",
        "1.98.1 ",
        "1.98.1\n",
        "",
        "１.98.1",
    ],
)
def test_rejects_floating_incomplete_and_nonstable_versions(channel: str) -> None:
    toolchain = mapping(tomllib.loads(RUST_TOOLCHAIN.read_text(encoding="utf-8")))
    mapping(toolchain["toolchain"])["channel"] = channel

    with pytest.raises(AssertionError):
        assert_repository_rust_toolchain(toolchain)


@pytest.mark.parametrize(
    ("field", "value"),
    [
        ("profile", "default"),
        ("components", ["clippy"]),
        ("components", ["rustfmt"]),
        ("components", ["clippy", "rustfmt", "rust-src"]),
        ("components", ["clippy", "rustfmt", "rustfmt"]),
        ("targets", ["x86_64-unknown-linux-gnu"]),
    ],
)
def test_retains_profile_components_and_declaration_checks(
    field: str, value: object
) -> None:
    toolchain = mapping(tomllib.loads(RUST_TOOLCHAIN.read_text(encoding="utf-8")))
    mapping(toolchain["toolchain"])[field] = value

    with pytest.raises(AssertionError):
        assert_repository_rust_toolchain(toolchain)


# Python Quality Workflow contracts.
def test_type_checks_keep_all_diagnostics_and_strict_analysis_enabled() -> None:
    project = mapping(
        tomllib.loads((ROOT / "pyproject.toml").read_text(encoding="utf-8"))
    )
    settings = mapping(mapping(project["tool"])["ty"])

    assert settings["rules"] == {"all": "error"}
    assert settings["analysis"] == {
        "strict-equality-semantics": True,
        "strict-generic-narrowing": True,
        "respect-type-ignore-comments": False,
    }
    environment = mapping(settings["environment"])

    assert environment["python-version"] == "3.14"
    assert environment["python-platform"] == "all"
    assert mapping(settings["terminal"])["error-on-warning"] is True
    assert "overrides" not in settings


@pytest.mark.parametrize(
    "path", [CI_WORKFLOW, NON_LINUX_CI_WORKFLOW], ids=lambda path: path.name
)
def test_quality_checks_use_frozen_dev_tools_without_editing_sources(
    path: Path,
) -> None:
    jobs = workflow_jobs(workflow_contract(path.read_text(encoding="utf-8")))
    steps = job_steps(jobs["quality"])
    python_setup = next(step for step in steps if step.get("uses") == SETUP_UV_ACTION)

    assert mapping(python_setup["with"])["python-version"] == "3.14"
    assert mapping(python_setup["with"])["activate-environment"] is True
    commands = [string(step["run"]) for step in steps if "run" in step]
    sync = "uv sync --frozen --group fuzz --no-install-project"
    checks = [
        "uv run --frozen --no-sync ruff format --check .",
        "uv run --frozen --no-sync ruff check --no-fix .",
        "uv run --frozen --no-sync ty check",
    ]
    assert set(checks) <= set(commands)
    assert all(commands.index(sync) < commands.index(command) for command in checks)

    assert commands.index(checks[-1]) == commands.index(checks[-2]) + 1
    wheel_commands = [
        string(step["run"]) for step in job_steps(jobs["wheel-smoke"]) if "run" in step
    ]

    assert "uv run --frozen pytest" in wheel_commands
    assert not any("unittest discover" in cmd for cmd in wheel_commands)


@pytest.mark.parametrize(
    "path", [CI_WORKFLOW, NON_LINUX_CI_WORKFLOW], ids=lambda path: path.name
)
def test_release_artifact_replays_run_without_formal_changes(path: Path) -> None:
    quality = workflow_jobs(workflow_document(path.read_text(encoding="utf-8")))[
        "quality"
    ]
    step = named_step(quality, "Release artifact tests")

    assert "if" not in quality
    assert "if" not in step
    assert {
        "tests/test_sbom_graph_oracle.py",
        "tests/test_sbom_capture_oracle.py",
        "tests/test_sbom_finalize_oracle.py",
        "tests/test_sbom_assembly_oracle.py",
        "tests/test_release_manifest_write_oracle.py",
        "tests/test_release_package_oracle.py",
        "tests/test_release_wheel_stage_oracle.py",
        "tests/test_pypi_wheel_preparation_oracle.py",
        "tests/test_pypi_index_verification_oracle.py",
        "tests/test_pypi_propagation_oracle.py",
        "tests/test_pypi_publication_oracle.py",
        "tests/test_pypi_upload_transport_oracle.py",
        "tests/test_pypi_artifact_handoff_oracle.py",
        "tests/test_pypi_artifact_producer_oracle.py",
        "tests/test_release_artifact_handoff_oracle.py",
        "tests/test_release_version_write_oracle.py",
    } <= set(shlex.split(string(step["run"])))


@pytest.mark.parametrize(
    "path", [CI_WORKFLOW, NON_LINUX_CI_WORKFLOW], ids=lambda path: path.name
)
def test_release_model_correspondence_is_selected(path: Path) -> None:
    quality = workflow_jobs(workflow_document(path.read_text(encoding="utf-8")))[
        "quality"
    ]
    step = named_step(quality, "Check release model correspondence")
    if path == CI_WORKFLOW:
        assert (
            step["if"] == "needs.changes.outputs.lean == 'true' || "
            "needs.changes.outputs.distribution == 'true'"
        )
    else:
        assert "if" not in step
    assert {
        "tests/test_release_tag_push_oracle.py",
        "tests/test_release.py::test_publish_script_matches_draft_publication_model",
        "tests/test_release.py::test_draft_asset_check_requires_a_complete_digest",
        "tests/test_release_dispatch_oracle.py",
        "tests/test_release_checksum_oracle.py",
        "tests/test_wheel_validation_oracle.py",
        "tests/test_release_admission_oracle.py",
        "tests/test_pypi_provenance.py",
        "tests/test_pypi_release.py",
    } <= set(shlex.split(string(step["run"])))


def test_boundary_contracts_run_pytest_after_frozen_environment_sync() -> None:
    jobs = workflow_jobs(workflow_contract(CI_WORKFLOW.read_text(encoding="utf-8")))
    job = jobs["boundary-contracts"]
    adapter_step = named_step(job, "Adapter shape and runner classification")
    pytest_command = (
        "uv run --frozen --no-sync pytest tests/test_boundary_contracts.py -v"
    )

    assert pytest_command in string(adapter_step["run"]).splitlines()
    steps = job_steps(job)
    sync_step = next(step for step in steps if step.get("run") == "uv sync --frozen")

    assert steps.index(sync_step) < steps.index(adapter_step)


# CI Rust job contracts.
def test_rust_jobs_install_only_their_classified_toolchain() -> None:
    workflow = CI_WORKFLOW.read_text(encoding="utf-8")
    decoded = workflow_document(workflow)

    assert set(
        workflow_jobs(decoded)
    ) == REPOSITORY_RUST_JOBS | COMPATIBILITY_RUST_JOBS | LEAN_JOBS | {
        "changes",
        "workflow-lint",
        "quint",
        "result",
    }
    assert "RUSTUP_TOOLCHAIN" not in workflow
    assert "rustup override" not in workflow
    assert "rustup default" not in workflow
    assert "rustup run" not in workflow
    assert "rustup update" not in workflow
    all_steps = [
        step for job in workflow_jobs(decoded).values() for step in job_steps(job)
    ]

    assert not any(
        "toolchain" in string(step.get("uses", "")).lower() for step in all_steps
    )
    install_commands = [
        line.strip()
        for step in all_steps
        for line in string(step.get("run", "")).splitlines()
        if line.strip().startswith("rustup toolchain install")
    ]

    assert sorted(install_commands) == sorted(
        ["rustup toolchain install"] * len(REPOSITORY_RUST_JOBS)
        + [
            "rustup toolchain install nightly-2026-12-27 --profile minimal",
            "rustup toolchain install nightly-2026-12-27 --profile minimal",
        ]
    )
    assert sorted(
        re.findall(r"(?m)\b(?:cargo|rustc|rustdoc) \+([^\s]+)", workflow)
    ) == sorted(["nightly-2026-12-27", "nightly-2026-12-27"])
    shuffle = job_block(workflow, "rust-shuffle")

    assert "cargo +nightly-2026-12-27 test" in shuffle


@pytest.mark.parametrize("job_name", sorted(REPOSITORY_RUST_JOBS))
def test_rust_job_installs_toolchain_before_its_first_rust_command(
    job_name: str,
) -> None:
    workflow = CI_WORKFLOW.read_text(encoding="utf-8")
    decoded = workflow_document(workflow)
    job = job_block(workflow, job_name)
    steps = job_steps(workflow_jobs(decoded)[job_name])

    install_indexes = [
        index
        for index, step in enumerate(steps)
        if step.get("run") == "rustup toolchain install"
    ]
    rust_command_indexes = [
        index
        for index, step in enumerate(steps)
        if re.search(
            r"(?m)^(?:cargo|rustc|rustdoc|uvx maturin|"
            r"python tools/verify_quint_connect\.py)\b",
            string(step.get("run", "")),
        )
    ]

    assert len(install_indexes) == 1
    assert rust_command_indexes
    assert install_indexes[0] < min(rust_command_indexes)
    assert re.search(r"(?:cargo|rustc|rustdoc) \+[^\s]+", job) is None


# Lean Audit Workflow contracts.
def run_toolchain_setup(
    tmp_path: Path, *, cached: bool, install_fails: bool = False
) -> subprocess.CompletedProcess[str]:
    workflow = workflow_document(CI_WORKFLOW.read_text(encoding="utf-8"))
    script = string(
        named_step(
            workflow_jobs(workflow)["lean-audit"], "Install pinned Lean toolchain"
        )["run"]
    )
    temporary = tmp_path
    elan_bin = temporary / ".elan" / "bin"
    elan_bin.mkdir(parents=True)
    elan = elan_bin / "elan"
    elan.write_text(
        f"""#!{git_bash_path(Path(sys.executable))}
import os
import sys
from pathlib import Path

args = sys.argv[1:]
cached = Path(os.environ["TEST_TOOLCHAIN_CACHE"])
toolchain = "leanprover/lean4:v4.37.1"
if args == ["toolchain", "install", toolchain]:
    if cached.exists():
        sys.exit("error: toolchain is already installed")
elif args != ["run", "--install", toolchain, "lean", "--version"]:
    sys.exit("unexpected toolchain selection or command")
if not cached.exists():
    if os.environ["TEST_INSTALL_FAILS"] == "1":
        sys.exit(23)
    cached.touch()
if args[0] == "run":
    print("Lean (version 4.37.1)")
""",
        encoding="utf-8",
        newline="\n",
    )
    elan.chmod(0o755)
    cached_toolchain = temporary / "cached-toolchain"
    if cached:
        cached_toolchain.touch()
    # The workflow script and fake elan executable are controlled fixtures.
    return subprocess.run(  # noqa: S603
        [bash_executable(), "-euo", "pipefail"],
        cwd=ROOT,
        env={
            **os.environ,
            "HOME": git_bash_path(temporary),
            "ELAN_HOME": str(temporary / ".elan"),
            "GITHUB_PATH": git_bash_path(temporary / "github-path"),
            "RUNNER_TEMP": git_bash_path(temporary),
            "TEST_TOOLCHAIN_CACHE": str(cached_toolchain),
            "TEST_INSTALL_FAILS": str(int(install_fails)),
        },
        input=script,
        check=False,
        capture_output=True,
        text=True,
        timeout=10,
    )


def test_toolchain_setup_executes_pinned_lean_without_cache(tmp_path: Path) -> None:
    completed = run_toolchain_setup(tmp_path, cached=False)

    assert completed.returncode == 0, completed.stderr
    assert "Lean (version 4.37.1)" in completed.stdout


def test_toolchain_setup_reuses_cache_without_installing(tmp_path: Path) -> None:
    completed = run_toolchain_setup(tmp_path, cached=True, install_fails=True)

    assert completed.returncode == 0, completed.stderr
    assert "Lean (version 4.37.1)" in completed.stdout


def test_toolchain_setup_propagates_install_failure(tmp_path: Path) -> None:
    completed = run_toolchain_setup(tmp_path, cached=False, install_fails=True)

    assert completed.returncode == 23, completed.stderr


def test_job_uses_pinned_tools_repository_toolchain_and_cache() -> None:
    workflow = workflow_contract(CI_WORKFLOW.read_text(encoding="utf-8"))
    job = workflow_jobs(workflow)["lean-audit"]

    assert job["needs"] == ["changes", "quality"]
    assert job["runs-on"] == "ubuntu-latest"
    assert job["timeout-minutes"] == 60
    assert job["if"] == "needs.changes.outputs.lean == 'true'"
    assert job_steps(job)[0] == {
        "uses": CHECKOUT_ACTION,
        "with": {"persist-credentials": False},
    }
    assert job_steps(job)[1] == {
        "uses": SETUP_UV_ACTION,
        "with": {"python-version": "3.14", "activate-environment": True},
    }
    cache = job_steps(job)[2]

    assert cache["uses"] == LEAN_CACHE_ACTION
    assert set(string(mapping(cache["with"])["path"]).splitlines()) == {
        "~/.elan/toolchains",
        "formal/HoiminOracle/.lake",
    }
    assert "formal/HoiminOracle/lean-toolchain" in string(mapping(cache["with"])["key"])
    assert "formal/HoiminOracle/lakefile.toml" in string(mapping(cache["with"])["key"])
    assert "formal/HoiminOracle/**/*.lean" in string(mapping(cache["with"])["key"])

    install = string(named_step(job, "Install pinned Lean toolchain")["run"])

    assert f"releases/download/{LEAN_ELAN_VERSION}/" in install
    assert 'echo "$HOME/.elan/bin" >> "$GITHUB_PATH"' in install
    assert (
        LEAN_TOOLCHAIN.read_text(encoding="utf-8").strip() == "leanprover/lean4:v4.37.1"
    )
    lakefile = mapping(tomllib.loads(LEAN_LAKEFILE.read_text(encoding="utf-8")))

    assert lakefile["moreLeanArgs"] == ["-j1", "-DElab.async=false"]
    artifact = job_steps(job)[-1]

    assert artifact["if"] == "always()"
    assert artifact["uses"] == UPLOAD_ARTIFACT_ACTION
    assert mapping(artifact["with"]) == {
        "name": "lean-audit-stats",
        "path": "${{ runner.temp }}/lean-audit",
        "if-no-files-found": "warn",
        "retention-days": 7,
    }


def test_report_graph_comparison_runs_after_lean_build() -> None:
    workflow = workflow_jobs(workflow_contract(CI_WORKFLOW.read_text(encoding="utf-8")))
    job = workflow["lean-audit"]
    steps = job_steps(job)
    comparison = named_step(job, "Compare report graphs from Lean and TLC")
    assert steps.index(comparison) > steps.index(
        named_step(job, "Run bounded Lean audit")
    )
    assert comparison["run"] == (
        'bash formal/quint/check-report-graphs.sh "$RUNNER_TEMP/lean-audit"'
    )
    assert (
        mapping(comparison["env"])["QUINT_HOME"]
        == mapping(workflow["quint"]["env"])["QUINT_HOME"]
    )


def test_bounded_audit_covers_every_module_and_generator(tmp_path: Path) -> None:
    workflow = workflow_document(CI_WORKFLOW.read_text(encoding="utf-8"))
    step = named_step(workflow_jobs(workflow)["lean-audit"], "Run bounded Lean audit")
    sources = lean_module_sources()
    module_count = len(sources)
    imports = {
        module: re.findall(
            r"(?m)^import ([A-Za-z0-9_.]+)$", source.read_text(encoding="utf-8")
        )
        for module, source in sources.items()
    }
    lakefile = mapping(tomllib.loads(LEAN_LAKEFILE.read_text(encoding="utf-8")))
    executable_names = [
        string(mapping(item)["name"]) for item in sequence(lakefile["lean_exe"])
    ]
    expected_prefix = [
        "tools/lean_resource_guard.py",
        "--timeout-seconds",
        "30",
        "--rss-limit-mib",
        "2048",
        "--sample-ms",
        "250",
        "--stats",
    ]
    expected_remaining = [
        *[["lake", "build", name] for name in LEAN_LIBRARIES],
        [
            "lake",
            "env",
            "lean",
            "-j1",
            "-DElab.async=false",
            "--run",
            "HoiminOracle/Checks/ResourceCleanupAuditMain.lean",
            "4",
        ],
        [
            "lake",
            "env",
            "lean",
            "-j1",
            "-DElab.async=false",
            "HoiminOracle/Checks/DefaultOperatorSelection.lean",
        ],
    ]
    for executable, corpus in LEAN_CORPUS_BY_EXECUTABLE.items():
        expected_remaining.append(["lake", "exe", executable, "--", "--check", corpus])
        expected_remaining.extend(
            ["lake", "exe", selected, "--", "--sensitivity"]
            for selected in (executable,)
            if selected in LEAN_SENSITIVITY_EXECUTABLES
        )
    expected_remaining.extend(
        ["lake", "exe", executable, "--", "--check-quint", "../quint/traces"]
        for executable in (
            "generate_analysis_diagnostics",
            "generate_candidate_dispatch",
            "generate_worker_settlement",
            "generate_completion",
            "generate_database_isolation",
            "generate_managed_environment",
            "generate_environment_disposal",
        )
    )
    expected_remaining.extend(
        [
            "lake",
            "exe",
            "generate_worker_settlement",
            "--",
            f"--check-{scenario}",
            f"corpus/worker-{scenario}.jsonl",
        ]
        for scenario in (
            "stream",
            "resume",
            "scheduler",
            "final-write",
            "delivery-wait",
            "archive",
            "receipt",
            "cleanup",
        )
    )
    expected_remaining.extend(
        ["lake", "exe", "generate_top_budget_projection", "--", flag, path]
        for flag, path in (
            ("--check-quint", "../quint/traces"),
            ("--check-overlap", "corpus/budget-overlap.jsonl"),
        )
    )
    expected_remaining.extend(
        ["lake", "exe", "generate_release_artifact_handoff", "--", flag, path]
        for flag, path in (
            ("--check-quint", "../quint/traces"),
            ("--check-graph", "../quint/release_assembly_recovery_graph.qnt"),
            ("--check-legacy", "../quint/release_legacy_checksum_cases.qnt"),
        )
    )
    staging_corpora = {
        "generate_release_manifest_write": (
            "--check-recovery",
            "corpus/release-manifest-recovery.jsonl",
        ),
        "generate_release_wheel_stage": (
            "--check-recovery",
            "corpus/release-wheel-recovery.jsonl",
        ),
        "generate_sbom_finalize": (
            "--check-recovery",
            "corpus/sbom-finalize-recovery.jsonl",
        ),
        "generate_pypi_wheel_preparation": (
            "--check-publication",
            "corpus/pypi-directory-publication.jsonl",
        ),
    }
    expected_remaining.extend(
        ["lake", "exe", executable, "--", flag, corpus]
        for executable, (flag, corpus) in staging_corpora.items()
    )
    process_companions = {
        "--check-drain": "corpus/process-output-drain.jsonl",
        "--check-spool": "corpus/process-spool-failure.jsonl",
        "--check-spool-pairs": "corpus/process-spool-pairs.jsonl",
        "--check-spool-partial": "corpus/process-spool-partial.jsonl",
        "--check-spool-reversal": "corpus/process-spool-reversal.jsonl",
        "--check-spool-counter": "corpus/process-spool-counter.jsonl",
        "--check-baseline": "corpus/baseline-output.jsonl",
        "--check-baseline-delivery": "corpus/baseline-delivery.jsonl",
        "--check-baseline-handoff": "corpus/baseline-handoff.jsonl",
        "--check-baseline-serial": "corpus/baseline-serial.jsonl",
        "--check-shutdown-window": "corpus/shutdown-window.jsonl",
        "--check-cancellation-gate": "corpus/cancellation-gate.jsonl",
        "--check-cancellation-pool": "corpus/cancellation-pool.jsonl",
        "--check-timed-admission": "corpus/timed-admission.jsonl",
        "--check-admission-reads": "corpus/admission-reads.jsonl",
        "--check-shared-admission": "corpus/shared-admission.jsonl",
        "--check-child-lifecycle": "corpus/child-lifecycle.jsonl",
        "--check-drain-accounting": "corpus/drain-accounting.jsonl",
        "--check-dispatch-registration": "corpus/dispatch-registration.jsonl",
        "--check-shell-drain": "corpus/shell-drain.jsonl",
        "--check-effect-queue": "corpus/effect-queue.jsonl",
        "--check-utf8": "corpus/baseline-utf8.jsonl",
        "--check-resume": "corpus/process-output-resume.jsonl",
    }
    expected_remaining.extend(
        ["lake", "exe", "generate_process_output", "--", flag, corpus]
        for flag, corpus in process_companions.items()
    )
    expected_remaining.append(
        [
            "lake",
            "exe",
            "generate_process_output",
            "--",
            "--check-effect-routing",
            "../../crates/hoimin-cli/src/shell/routing.rs",
        ]
    )
    session_companions = {
        "--check-load-recheck": "corpus/session-load-recheck.jsonl",
        "--check-finish-wait": "corpus/session-finish-wait.jsonl",
        "--check-finish-deadline": "corpus/session-finish-deadline.jsonl",
        "--check-persist-deadline": "corpus/session-persist-deadline.jsonl",
    }
    expected_remaining.extend(
        ["lake", "exe", "generate_session", "--", "--depth", "4", flag, corpus]
        for flag, corpus in session_companions.items()
    )
    finalization_companions = [
        ("generate_shutdown", "--check-metrics", "corpus/shutdown-metrics.jsonl"),
        ("generate_worker_metrics", "--check-stages", "corpus/stage-metrics.jsonl"),
        (
            "generate_worker_metrics",
            "--check-stages-cli",
            "corpus/stage-metrics-cli.jsonl",
        ),
        (
            "generate_worker_metrics",
            "--check-validation",
            "corpus/metrics-validation.jsonl",
        ),
        (
            "generate_timeout_limit",
            "--check-resource-sizes",
            "corpus/resource-sizes.jsonl",
        ),
        (
            "generate_timeout_limit",
            "--check-snapshot-reads",
            "corpus/snapshot-reads.jsonl",
        ),
        (
            "generate_timeout_limit",
            "--check-bounded-file-reads",
            "corpus/bounded-file-reads.jsonl",
        ),
        (
            "generate_survivor_review",
            "--check-review-sources",
            "corpus/review-sources.jsonl",
        ),
        (
            "generate_survivor_review",
            "--check-review-report-admission",
            "corpus/review-report-admission.jsonl",
        ),
        (
            "generate_survivor_review",
            "--check-review-store-destination",
            "corpus/review-store-destination.jsonl",
        ),
        (
            "generate_survivor_review",
            "--check-review-listing",
            "corpus/review-listing.jsonl",
        ),
        (
            "generate_survivor_review",
            "--check-review-record",
            "corpus/review-record.jsonl",
        ),
        (
            "generate_survivor_review",
            "--check-review-store-publication",
            "corpus/review-store-publication.jsonl",
        ),
        (
            "generate_survivor_review",
            "--check-review-store-admission",
            "corpus/review-store-admission.jsonl",
        ),
        (
            "generate_survivor_review",
            "--check-review-store-snapshot",
            "corpus/review-store-snapshot.jsonl",
        ),
        (
            "generate_progress_input",
            "--check-duplicates",
            "corpus/progress-duplicates.jsonl",
        ),
        (
            "generate_progress_input",
            "--check-buffered-comparison",
            "corpus/progress-buffered-comparison.jsonl",
        ),
        (
            "generate_candidate_span",
            "--check-source-coordinates",
            "corpus/source-coordinates.jsonl",
        ),
        (
            "generate_candidate_span",
            "--check-source-declaration",
            "corpus/source-declaration.jsonl",
        ),
        (
            "generate_candidate_span",
            "--check-delimiter-depth",
            "corpus/delimiter-depth.jsonl",
        ),
        (
            "generate_candidate_span",
            "--check-source-escape",
            "corpus/source-escape.jsonl",
        ),
        (
            "generate_candidate_span",
            "--check-regex-literal-span",
            "corpus/regex-literal-span.jsonl",
        ),
        (
            "generate_candidate_span",
            "--check-format-spec",
            "corpus/format-spec.jsonl",
        ),
        (
            "generate_candidate_span",
            "--check-format-removal",
            "corpus/format-removal.jsonl",
        ),
        (
            "generate_candidate_span",
            "--check-ast-depth",
            "corpus/ast-depth.jsonl",
        ),
        (
            "generate_candidate_span",
            "--check-symbol-catalog",
            "corpus/symbol-catalog.jsonl",
        ),
        (
            "generate_candidate_span",
            "--check-candidate-selection",
            "corpus/candidate-selection.jsonl",
        ),
        (
            "generate_candidate_span",
            "--check-source-locations",
            "corpus/source-locations.jsonl",
        ),
        (
            "generate_candidate_span",
            "--check-candidate-locations",
            "corpus/candidate-locations.jsonl",
        ),
        (
            "generate_candidate_span",
            "--check-analyzer-source-admission",
            "corpus/analyzer-source-admission.jsonl",
        ),
        (
            "generate_exception_hierarchy",
            "--check-acquisition",
            "corpus/exception-acquisition.jsonl",
        ),
        (
            "generate_environment_fingerprint",
            "--check-import-roots",
            "corpus/import-roots.jsonl",
        ),
        (
            "generate_environment_fingerprint",
            "--check-operator-selectors",
            "corpus/operator-selectors.jsonl",
        ),
        (
            "generate_environment_fingerprint",
            "--check-relative-path",
            "corpus/relative-path.jsonl",
        ),
        (
            "generate_environment_fingerprint",
            "--check-target-path",
            "corpus/target-path.jsonl",
        ),
        (
            "generate_managed_environment",
            "--check-inputs",
            "corpus/environment-inputs.jsonl",
        ),
        (
            "generate_managed_environment",
            "--check-selection",
            "corpus/environment-selection.jsonl",
        ),
        (
            "generate_managed_environment",
            "--check-admission",
            "corpus/environment-admission.jsonl",
        ),
        (
            "generate_managed_environment",
            "--check-binding",
            "corpus/environment-binding.jsonl",
        ),
        (
            "generate_managed_environment",
            "--check-routing",
            "corpus/environment-routing.jsonl",
        ),
        (
            "generate_managed_environment",
            "--check-sparse",
            "corpus/environment-sparse.jsonl",
        ),
        (
            "generate_environment_disposal",
            "--check-completion",
            "corpus/environment-completion.jsonl",
        ),
        ("generate_changed_context", "--check-config", "corpus/changed-config.jsonl"),
        (
            "generate_changed_context",
            "--check-selector-syntax",
            "corpus/selector-syntax.jsonl",
        ),
        (
            "generate_changed_context",
            "--check-symbol-resolution",
            "corpus/symbol-resolution.jsonl",
        ),
        (
            "generate_changed_context",
            "--check-discovery-scope",
            "corpus/discovery-scope.jsonl",
        ),
        (
            "generate_changed_context",
            "--check-bounded-file-discovery",
            "corpus/bounded-file-discovery.jsonl",
        ),
        (
            "generate_changed_context",
            "--check-line-coverage",
            "corpus/line-coverage.jsonl",
        ),
        (
            "generate_changed_context",
            "--check-git-inventory",
            "corpus/git-inventory.jsonl",
        ),
        ("generate_changed_context", "--check-git-patch", "corpus/git-patch.jsonl"),
        ("generate_changed_context", "--check-git-quote", "corpus/git-quote.jsonl"),
        ("generate_changed_context", "--check-git-numstat", "corpus/git-numstat.jsonl"),
        (
            "generate_changed_lines",
            "--check-physical-rows",
            "corpus/git-physical-rows.jsonl",
        ),
        ("generate_changed_lines", "--check-git-worktree", "corpus/git-worktree.jsonl"),
        (
            "generate_changed_lines",
            "--check-git-tracked-rows",
            "corpus/git-tracked-rows.jsonl",
        ),
        (
            "generate_changed_lines",
            "--check-git-resolution",
            "corpus/git-resolution.jsonl",
        ),
        ("generate_changed_lines", "--check-git-capture", "corpus/git-capture.jsonl"),
        (
            "generate_changed_lines",
            "--check-git-lifecycle",
            "corpus/git-lifecycle.jsonl",
        ),
        (
            "generate_changed_lines",
            "--check-git-admission",
            "corpus/git-admission.jsonl",
        ),
        (
            "generate_resume_budget",
            "--check-recheck",
            "corpus/resume-budget-recheck.jsonl",
        ),
    ]
    expected_remaining.extend(
        ["lake", "exe", executable, "--", flag, corpus]
        for executable, flag, corpus in finalization_companions
    )
    disk_companions = {
        "--check-report-evidence": "corpus/disk-report-evidence.jsonl",
        "--check-finalization-errors": "corpus/disk-finalization-errors.jsonl",
        "--check-meter": "corpus/disk-meter.jsonl",
        "--check-statistics": "corpus/disk-statistics.jsonl",
        "--check-final-capacity": "corpus/disk-final-capacity.jsonl",
        "--check-delivery": "corpus/disk-delivery.jsonl",
        "--check-report-admission": "corpus/report-admission.jsonl",
        "--check-report-recovery": "corpus/report-recovery.jsonl",
    }
    expected_remaining.extend(
        ["lake", "exe", "generate_disk_guard", "--", flag, corpus]
        for flag, corpus in disk_companions.items()
    )
    corpus_paths = {
        path.relative_to(LEAN_ORACLE).as_posix()
        for path in (LEAN_ORACLE / "corpus").glob("*.jsonl")
    }

    completed, calls = lean_gate_invocations(tmp_path, string(step["run"]))
    arguments = [call["argv"] for call in calls]
    stats_paths = [args[8] for args in arguments]
    guarded_commands = [args[10:] for args in arguments]
    module_commands = guarded_commands[:module_count]
    modules = [command[2][1:-2] for command in module_commands]
    positions = {module: index for index, module in enumerate(modules)}

    assert step["working-directory"] == "formal/HoiminOracle"
    assert step["shell"] == "bash"
    assert completed.returncode == 0, completed.stderr
    assert all(args[:8] == expected_prefix and args[9] == "--" for args in arguments)
    assert len(stats_paths) == len(set(stats_paths))
    assert all("/runner/lean-audit/" in path for path in stats_paths)
    assert sources
    assert all(
        command[:2] == ["lake", "build"]
        and command[2].startswith("+")
        and command[2].endswith(":o")
        for command in module_commands
    )
    assert set(modules) == set(sources)
    assert len(modules) == len(set(modules))
    assert all(
        positions[dependency] < positions[module]
        for module, dependencies in imports.items()
        for dependency in set(dependencies).intersection(positions)
    ), "dependencies must be built before their importers"
    assert executable_names == list(LEAN_CORPUS_BY_EXECUTABLE)
    assert guarded_commands[module_count:] == expected_remaining
    assert (
        set(LEAN_CORPUS_BY_EXECUTABLE.values())
        | {
            "corpus/budget-overlap.jsonl",
            "corpus/worker-stream.jsonl",
            "corpus/worker-resume.jsonl",
            "corpus/worker-scheduler.jsonl",
            "corpus/worker-final-write.jsonl",
            "corpus/worker-delivery-wait.jsonl",
            "corpus/worker-archive.jsonl",
            "corpus/worker-receipt.jsonl",
            "corpus/worker-cleanup.jsonl",
        }
        | {corpus for _, corpus in staging_corpora.values()}
        | set(process_companions.values())
        | set(disk_companions.values())
        | set(session_companions.values())
        | {corpus for _, _, corpus in finalization_companions}
        == corpus_paths
    )


def test_bounded_audit_stops_after_the_first_failed_gate(tmp_path: Path) -> None:
    workflow = workflow_document(CI_WORKFLOW.read_text(encoding="utf-8"))
    script = string(
        named_step(
            workflow_jobs(workflow)["lean-audit"],
            "Run bounded Lean audit",
        )["run"]
    )

    completed, calls = lean_gate_invocations(tmp_path, script, fail_at=4)

    assert completed.returncode == 23
    assert len(calls) == 4


def test_resource_cleanup_failure_stops_before_corpus_checks(tmp_path: Path) -> None:
    workflow = workflow_document(CI_WORKFLOW.read_text(encoding="utf-8"))
    script = string(
        named_step(workflow_jobs(workflow)["lean-audit"], "Run bounded Lean audit")[
            "run"
        ]
    )
    resource_gate = len(lean_module_sources()) + len(LEAN_LIBRARIES) + 1

    completed, calls = lean_gate_invocations(tmp_path, script, fail_at=resource_gate)

    assert completed.returncode == 23
    assert len(calls) == resource_gate
    assert calls[-1]["argv"][10:] == [
        "lake",
        "env",
        "lean",
        "-j1",
        "-DElab.async=false",
        "--run",
        "HoiminOracle/Checks/ResourceCleanupAuditMain.lean",
        "4",
    ]


# Platform Execution Policy contracts.
def test_automatic_ci_hosted_matrices_are_linux_only() -> None:
    workflow = CI_WORKFLOW.read_text(encoding="utf-8")
    decoded = workflow_document(workflow)
    jobs = workflow_jobs(decoded)

    assert trigger_events(workflow) == {
        "pull_request",
        "schedule",
        "merge_group",
        "workflow_dispatch",
    }
    assert "windows-latest" not in workflow
    assert "macos-15" not in workflow
    assert all(isinstance(job["runs-on"], (str, list)) for job in jobs.values())
    matrix_runner_jobs = {
        job_name
        for job_name, job in jobs.items()
        if job["runs-on"] == "${{ matrix.os }}"
    }

    assert matrix_runner_jobs == AUTOMATIC_LINUX_MATRIX_JOBS


@pytest.mark.parametrize(
    ("job_name", "expected_matrix"),
    [
        ("quality", {"os": ["ubuntu-latest"]}),
        ("rust", {"os": ["ubuntu-latest"], "python": ["3.14", "3.15"]}),
        ("core-dependency-purity", {"os": ["ubuntu-latest"]}),
        ("wheel-smoke", {"os": ["ubuntu-latest"]}),
    ],
    ids=["quality", "rust", "core-dependency-purity", "wheel-smoke"],
)
def test_automatic_ci_job_has_linux_matrix(
    job_name: str, expected_matrix: dict[str, list[str]]
) -> None:
    jobs = workflow_jobs(workflow_document(CI_WORKFLOW.read_text(encoding="utf-8")))

    matrix = mapping(jobs[job_name]["strategy"])["matrix"]

    assert matrix == expected_matrix


def test_pull_request_ci_uses_no_runner_label_arrays() -> None:
    jobs = workflow_jobs(workflow_document(CI_WORKFLOW.read_text(encoding="utf-8")))

    runners = [
        job["runs-on"] for job in jobs.values() if isinstance(job["runs-on"], list)
    ]

    assert runners == [], "Keep self-hosted runners outside pull request CI"


def test_automatic_ci_literal_runners_use_ubuntu() -> None:
    jobs = workflow_jobs(workflow_document(CI_WORKFLOW.read_text(encoding="utf-8")))

    runners = [
        runner
        for job in jobs.values()
        if isinstance(runner := job["runs-on"], str) and runner != "${{ matrix.os }}"
    ]

    assert all(runner == "ubuntu-latest" for runner in runners)


def test_non_linux_ci_has_only_a_manual_trigger() -> None:
    workflow = NON_LINUX_CI_WORKFLOW.read_text(encoding="utf-8")
    decoded = workflow_document(workflow)

    assert set(decoded) == {"name", True, "permissions", "concurrency", "env", "jobs"}
    assert trigger_events(workflow) == {"workflow_dispatch"}
    assert decoded[True] == {"workflow_dispatch": None}
    assert decoded["permissions"] == {"contents": "read"}


def test_manual_non_linux_jobs_are_complete() -> None:
    workflow = NON_LINUX_CI_WORKFLOW.read_text(encoding="utf-8")

    jobs = workflow_jobs(workflow_document(workflow))

    assert set(jobs) == set(MANUAL_NON_LINUX_JOB_NAMES) | {
        "windows-resource-scope",
        "windows-metrics-destinations",
    }
    assert "ubuntu-latest" not in workflow
    assert all("if" not in job for job in jobs.values())


@pytest.mark.parametrize(
    ("suite", "command"),
    [
        ("unit", "cargo test --workspace --lib --bins -- --test-threads=2"),
        ("unit", "cargo test --workspace --doc"),
        ("integration", "cargo test --workspace --test '*' -- --test-threads=2"),
        (
            "auxiliary",
            "cargo test --locked -p hoimin-cli --example generate_cli_reference",
        ),
        (
            "auxiliary",
            (
                "cargo run --locked -p hoimin-cli --example generate_cli_reference "
                "-- --check"
            ),
        ),
    ],
    ids=["libraries-binaries", "doctests", "integration", "example", "reference"],
)
def test_windows_rust_partition_preserves_required_check(
    suite: str, command: str
) -> None:
    # Arrange
    jobs = workflow_jobs(
        workflow_document(NON_LINUX_CI_WORKFLOW.read_text(encoding="utf-8"))
    )

    # Act
    job = jobs.get("windows-rust", {})
    selected = [step for step in job_steps(job) if step.get("run") == command]

    # Assert
    assert selected == [{"if": f"matrix.suite == '{suite}'", "run": command}]


def test_windows_rust_partitions_keep_native_interpreters_and_deadline() -> None:
    # Arrange
    jobs = workflow_jobs(
        workflow_document(NON_LINUX_CI_WORKFLOW.read_text(encoding="utf-8"))
    )

    # Act
    job = jobs.get("windows-rust", {})

    # Assert
    assert job.get("runs-on") == "windows-latest"
    assert job["timeout-minutes"] == 30
    assert job["strategy"] == {
        "fail-fast": False,
        "matrix": {
            "python": ["3.14", "3.15"],
            "suite": ["unit", "integration", "auxiliary"],
        },
    }
    assert mapping(job["env"])["UV_PYTHON"] == "${{ matrix.python }}"
    assert mapping(job["env"])["CARGO_BUILD_JOBS"] == "2"


@pytest.mark.parametrize(
    ("job_name", "expected_name"),
    list(MANUAL_NON_LINUX_JOB_NAMES.items()),
    ids=list(MANUAL_NON_LINUX_JOB_NAMES),
)
def test_manual_non_linux_job_is_independent(job_name: str, expected_name: str) -> None:
    jobs = workflow_jobs(
        workflow_document(NON_LINUX_CI_WORKFLOW.read_text(encoding="utf-8"))
    )

    job = jobs[job_name]

    assert job["name"] == expected_name
    assert "needs" not in job
    assert "outputs" not in job


@pytest.mark.parametrize(
    "job_name", [name for name in MANUAL_NON_LINUX_JOB_NAMES if name != "windows-rust"]
)
def test_manual_non_linux_job_preserves_automatic_steps(job_name: str) -> None:
    automatic = workflow_jobs(
        workflow_document(CI_WORKFLOW.read_text(encoding="utf-8"))
    )
    manual = workflow_jobs(
        workflow_document(NON_LINUX_CI_WORKFLOW.read_text(encoding="utf-8"))
    )
    native_steps = {
        "rust": {
            "Test completed review-store publication",
            "Test session database admission",
        },
    }
    automatic_steps = [
        {
            key: value
            for key, value in step.items()
            if key != "if"
            or value
            not in {
                "needs.changes.outputs.rust == 'true'",
                (
                    "needs.changes.outputs.lean == 'true' || "
                    "needs.changes.outputs.distribution == 'true'"
                ),
            }
        }
        for step in job_steps(automatic[job_name])
    ]

    manual_steps = [
        {
            key: value
            for key, value in step.items()
            if key != "if" or value != "runner.os != 'Windows'"
        }
        for step in job_steps(manual[job_name])
        if step.get("name")
        not in {
            "Show native Windows disk-name acceptance",
            "Test Windows workspace with two harness threads",
        }
        | native_steps.get(job_name, set())
    ]

    assert manual_steps == automatic_steps


@pytest.mark.parametrize(
    ("name", "test_filter"),
    [
        ("Test completed review-store publication", "review::store_tests"),
        ("Test session database admission", "session::schema::tests"),
    ],
    ids=["review-store", "session-admission"],
)
def test_manual_rust_native_check_runs_before_workspace_suite(
    name: str, test_filter: str
) -> None:
    jobs = workflow_jobs(
        workflow_document(NON_LINUX_CI_WORKFLOW.read_text(encoding="utf-8"))
    )
    steps = job_steps(jobs["rust"])

    native = [step for step in steps if step.get("name") == name]
    workspace_index = next(
        index
        for index, step in enumerate(steps)
        if isinstance(command := step.get("run"), str)
        and command.startswith("cargo test --workspace")
    )

    assert native == [
        {
            "name": name,
            "env": {"CARGO_BUILD_JOBS": "2"},
            "run": "cargo test --locked -p hoimin-cli --lib "
            f"{test_filter} -- --test-threads=2",
        }
    ]
    assert steps.index(native[0]) < workspace_index


@pytest.mark.parametrize(
    ("job_name", "expected_matrix"),
    [
        ("quality", {"os": ["windows-latest", "macos-15"]}),
        ("rust", {"os": ["macos-15"], "python": ["3.14", "3.15"]}),
        ("wheel-smoke", {"os": ["windows-latest", "macos-15"]}),
    ],
    ids=["quality", "rust", "wheel-smoke"],
)
def test_manual_non_linux_job_has_platform_matrix(
    job_name: str, expected_matrix: dict[str, list[str]]
) -> None:
    jobs = workflow_jobs(
        workflow_document(NON_LINUX_CI_WORKFLOW.read_text(encoding="utf-8"))
    )

    job = jobs[job_name]

    assert mapping(job["strategy"]) == {"fail-fast": False, "matrix": expected_matrix}
    assert job["runs-on"] == "${{ matrix.os }}"


def test_manual_dependency_purity_runs_on_windows_without_matrix() -> None:
    jobs = workflow_jobs(
        workflow_document(NON_LINUX_CI_WORKFLOW.read_text(encoding="utf-8"))
    )

    purity = jobs["core-dependency-purity"]

    assert "strategy" not in purity
    assert purity["runs-on"] == "windows-latest"


@pytest.mark.parametrize("upload", [True, False])
def test_manual_non_linux_step_conditions(*, upload: bool) -> None:
    jobs = workflow_jobs(
        workflow_document(NON_LINUX_CI_WORKFLOW.read_text(encoding="utf-8"))
    )
    expected_conditions = {
        True: {(True, "always()"), (True, "always() && matrix.suite == 'auxiliary'")},
        False: {
            (False, None),
            (True, "matrix.suite == 'unit'"),
            (True, "matrix.suite == 'integration'"),
            (True, "matrix.suite == 'auxiliary'"),
        },
    }
    steps = [
        step
        for job in jobs.values()
        for step in job_steps(job)
        if string(step.get("uses", "")).startswith("actions/upload-artifact@") == upload
    ]

    conditions = {("if" in step, step.get("if")) for step in steps}

    assert steps
    assert conditions == expected_conditions[upload]


def test_windows_resource_scope_runs_native_acceptance_independently() -> None:
    jobs = workflow_jobs(
        workflow_contract(NON_LINUX_CI_WORKFLOW.read_text(encoding="utf-8"))
    )

    assert "windows-resource-scope" in jobs
    assert jobs["windows-resource-scope"] == {
        "name": "Manual Windows resource scope",
        "runs-on": "windows-latest",
        "timeout-minutes": 20,
        "steps": [
            {"uses": CHECKOUT_ACTION, "with": {"persist-credentials": False}},
            CACHED_UV_SETUP,
            {
                "name": "Install repository Rust toolchain",
                "run": "rustup toolchain install",
            },
            {"run": "uv sync --frozen"},
            {
                "run": (
                    "cargo clippy -p hoimin-cli --lib --test process_handler "
                    "--test windows_resource_scope "
                    "--all-features -- -D warnings"
                )
            },
            {
                "run": (
                    "cargo test -p hoimin-cli --all-features "
                    "--lib resource::windows::tests -- --nocapture"
                )
            },
            {
                "run": (
                    "cargo test -p hoimin-cli --all-features --lib "
                    "portable_job_requires_fresh_accounting_after_termination_request "
                    "-- --nocapture"
                )
            },
            {
                "run": (
                    "cargo test -p hoimin-cli --all-features "
                    "--test process_handler job_object -- --nocapture"
                )
            },
            {
                "run": (
                    "cargo test -p hoimin-cli --all-features "
                    "--test windows_resource_scope -- --nocapture"
                )
            },
        ],
    }


def test_windows_metrics_destinations_runs_native_acceptance_independently() -> None:
    jobs = workflow_jobs(
        workflow_contract(NON_LINUX_CI_WORKFLOW.read_text(encoding="utf-8"))
    )

    assert "windows-metrics-destinations" in jobs
    assert jobs["windows-metrics-destinations"] == {
        "name": "Manual Windows metrics destinations",
        "runs-on": "windows-latest",
        "timeout-minutes": 25,
        "env": {"HOIMIN_REQUIRE_WINDOWS_SYMLINKS": "1"},
        "steps": [
            {"uses": CHECKOUT_ACTION, "with": {"persist-credentials": False}},
            CACHED_UV_SETUP,
            {
                "name": "Install repository Rust toolchain",
                "run": "rustup toolchain install",
            },
            {"run": "uv sync --frozen"},
            {
                "run": (
                    "cargo clippy -p hoimin-cli --lib "
                    "--test metrics_destinations --all-features "
                    "-- -D warnings"
                )
            },
            {
                "run": (
                    "cargo test -p hoimin-cli --all-features "
                    "--lib metrics_destination::tests -- --nocapture"
                )
            },
            {
                "run": (
                    "cargo test -p hoimin-cli --all-features "
                    "--test metrics_destinations -- --nocapture"
                )
            },
        ],
    }


# Latest Stable Canary contracts.
def test_latest_stable_canary_is_isolated_and_environment_complete() -> None:
    workflow = STABLE_CANARY_WORKFLOW.read_text(encoding="utf-8")
    decoded = workflow_contract(workflow)

    assert set(decoded) == {"name", True, "permissions", "concurrency", "env", "jobs"}
    assert decoded["name"] == "Latest stable Rust canary"
    assert trigger_events(workflow) == {"schedule", "workflow_dispatch"}
    assert decoded["permissions"] == {"contents": "read"}
    assert mapping(decoded[True])["schedule"] == [{"cron": "0 3 * * 1"}]
    assert mapping(decoded[True])["workflow_dispatch"] is None
    assert set(workflow_jobs(decoded)) == {"stable"}
    job = workflow_jobs(decoded)["stable"]

    assert set(job) == {"name", "runs-on", "env", "steps"}
    assert job["name"] == "Rust stable canary"
    assert job["runs-on"] == "ubuntu-latest"
    assert job["env"] == {
        "CARGO_PROFILE_DEV_DEBUG": "0",
        "CARGO_PROFILE_TEST_DEBUG": "0",
        "CARGO_INCREMENTAL": "0",
        "CARGO_BUILD_JOBS": "2",
    }
    assert job_steps(job) == [
        {"uses": CHECKOUT_ACTION, "with": {"persist-credentials": False}},
        CACHED_UV_SETUP,
        {
            "name": "Install latest stable Rust tooling",
            "run": (
                "rustup toolchain install stable --profile minimal "
                "--component rustfmt --component clippy"
            ),
        },
        {"run": "uv sync --frozen"},
        {"run": "cargo +stable fmt --all -- --check"},
        {
            "run": (
                "cargo +stable clippy --workspace --all-targets "
                "--all-features -- -D warnings"
            )
        },
        {
            "name": "Remove Clippy build artifacts",
            "run": "cargo +stable clean",
        },
        {"run": "cargo +stable test --workspace"},
    ]
    assert "rust-stable-canary" not in CI_WORKFLOW.read_text(encoding="utf-8")


# Toolchain Release Documentation contracts.
def test_release_has_no_toolchain_override() -> None:
    release = RELEASE_WORKFLOW.read_text(encoding="utf-8")

    assert "RUSTUP_TOOLCHAIN" not in release
    assert "rust-toolchain:" not in release


def test_development_guide_updates_pin_and_minimum_version_together() -> None:
    guide = DEVELOPMENT_GUIDE.read_text(encoding="utf-8")

    assert "## Pinned Rust toolchain" in guide
    assert "rust-toolchain.toml" in guide
    assert "major.minor.patch" in guide
    assert "Update the pin and minimum supported Rust version together" in guide
    expected_commands = [
        "uv sync --frozen --group fuzz --no-install-project",
        "uv run --frozen --no-sync ruff format --check .",
        "uv run --frozen --no-sync ruff check --no-fix .",
        "uv run --frozen --no-sync ty check",
        "cargo fmt --all -- --check",
        "cargo fmt --manifest-path vendor/ruff_python_parser/Cargo.toml -- --check",
        "cargo clippy --workspace --all-targets --all-features -- -D warnings",
        ("cargo clippy --locked -p ruff_python_parser --lib --no-deps -- -D warnings"),
        "cargo test --workspace",
        "cargo test -p hoimin-core --features contracts",
        "cargo test -p hoimin-cli --features contracts",
        "uv run --frozen pytest",
        "uvx maturin==1.17.0 build --release --locked",
        "uv sync --frozen --no-install-project",
        "uv run --frozen --no-sync python tests/wheel_smoke.py",
        (
            "uv run --no-project --python 3.15 --with packaging==26.4 "
            "python tests/wheel_smoke.py"
        ),
    ]
    fence = chr(96) * 3
    prefix = (
        "Run the quality gates locally with the same commands used in CI:"
        f"\n\n{fence}console\n"
    )
    start = guide.index(prefix) + len(prefix)
    end = guide.index(f"\n{fence}", start)

    assert guide[start:end].splitlines() == expected_commands
    assert "uv run maturin build --release" not in guide


def test_development_guide_documents_one_shot_non_linux_ci() -> None:
    guide = DEVELOPMENT_GUIDE.read_text(encoding="utf-8")
    normalized = " ".join(guide.split())

    assert "## CI platform execution policy" in guide
    assert "Linux CI consumes runner capacity" in normalized
    assert "not a dependency or merge condition" in normalized
    assert "once against the final ref" in normalized
    assert guide.count(MANUAL_NON_LINUX_CI_COMMAND) == 1


# Shuffle Workflow contracts.
def test_minimum_rust_version_matches_the_repository_toolchain() -> None:
    manifest = mapping(tomllib.loads(CARGO_MANIFEST.read_text(encoding="utf-8")))
    toolchain = mapping(tomllib.loads(RUST_TOOLCHAIN.read_text(encoding="utf-8")))
    minimum = mapping(mapping(manifest["workspace"])["package"])["rust-version"]

    assert minimum == mapping(toolchain["toolchain"])["channel"]


def test_wheel_smoke_build_starts_from_an_empty_artifact_directory() -> None:
    workflow = CI_WORKFLOW.read_text(encoding="utf-8")
    wheel_smoke = job_block(workflow, "wheel-smoke")

    unit_tests = "uv run --frozen pytest"
    reset = (
        'python -c "import shutil; '
        "shutil.rmtree('target/wheels', ignore_errors=True)\""
    )
    build = "uvx maturin==1.17.0 build --release --locked"
    smoke = "uv run --frozen --no-sync python tests/wheel_smoke.py"

    assert wheel_smoke.index(unit_tests) < wheel_smoke.index(reset)
    assert wheel_smoke.index(reset) < wheel_smoke.index(build)
    assert wheel_smoke.index(build) < wheel_smoke.index(smoke)


def test_shuffle_job_is_pinned_isolated_and_complete() -> None:
    workflow = CI_WORKFLOW.read_text(encoding="utf-8")

    stable = job_block(workflow, "rust")

    assert "matrix:\n        os: [ubuntu-latest]" in stable
    assert re.search(r"(?m)^      - run: cargo test --workspace$", stable) is not None
    assert "  rust-shuffle:\n" in workflow
    shuffle = job_block(workflow, "rust-shuffle")

    assert "    needs: [changes, quality]" in shuffle
    assert re.search(r"(?m)^    runs-on: ubuntu-latest$", shuffle) is not None
    assert "python-version: '3.14'" in shuffle
    assert (
        re.search(
            (
                r"(?m)^        run: rustup toolchain install "
                r"nightly-2026-12-27 --profile minimal$"
            ),
            shuffle,
        )
        is not None
    )
    assert re.search(r"(?m)^      - run: uv sync --frozen$", shuffle) is not None
    assert (
        re.search(
            (
                r"(?m)^        run: cargo \+nightly-2026-12-27 test --workspace -- "
                r"-Z unstable-options --shuffle$"
            ),
            shuffle,
        )
        is not None
    )


def test_stable_quality_matrix_and_release_workflow_remain_nightly_free() -> None:
    workflow = CI_WORKFLOW.read_text(encoding="utf-8")
    quality = job_block(workflow, "quality")
    release = RELEASE_WORKFLOW.read_text(encoding="utf-8")

    assert "matrix:\n        os: [ubuntu-latest]" in quality
    assert "nightly-2026-12-27" not in release
    assert "--shuffle" not in release


def test_development_guide_documents_seed_replay() -> None:
    guide = DEVELOPMENT_GUIDE.read_text(encoding="utf-8")

    assert (
        "cargo +nightly-2026-12-27 test --workspace -- -Z unstable-options --shuffle\n"
    ) in guide
    assert (
        "cargo +nightly-2026-12-27 test --workspace -- \\\n"
        "  -Z unstable-options --shuffle-seed <SEED>\n"
    ) in guide


# Trigger Reachability contracts.
def test_job_event_extraction_covers_multiline_expressions_and_quote_styles() -> None:
    workflow = """\
name: fixture
on:
  pull_request:
permissions:
  contents: read
jobs:
  guarded:
    if: >-
      ${{ github.event_name == "push" ||
          github.event_name == 'workflow_dispatch' }}
    runs-on: ubuntu-latest
"""

    assert job_event_conditions(workflow) == {"push", "workflow_dispatch"}


def test_every_job_event_condition_is_reachable_from_a_workflow_trigger() -> None:
    workflow = CI_WORKFLOW.read_text(encoding="utf-8")
    release = RELEASE_WORKFLOW.read_text(encoding="utf-8")
    assert job_event_conditions(workflow) <= trigger_events(workflow)
    assert job_event_conditions(release) <= trigger_events(release)


def test_delegated_cgroup_job_remains_main_only_opted_in_and_fail_closed() -> None:
    workflow = RELEASE_WORKFLOW.read_text(encoding="utf-8")
    delegated = job_block(workflow, "linux-cgroup-v2-hard")

    assert "github.event_name == 'push'" in delegated
    assert "github.ref == 'refs/heads/main'" in delegated
    assert "vars.HOIMIN_CGROUP_V2_DELEGATED == 'true'" in delegated
    assert "needs.merged-commit.outputs.eligible == 'true'" in delegated
    assert "needs.changes.outputs.cgroup == 'true'" in delegated
    assert delegated.index("rustup toolchain install") < delegated.index("cargo test")
    assert "runs-on: [self-hosted, linux, x64, cgroup-v2-delegated]" in delegated
    assert "! grep -Fq 'SKIP:' cgroup-v2.log" in delegated


# Release Workflow contracts.
@given(
    version=st.tuples(
        st.integers(min_value=0, max_value=999),
        st.integers(min_value=0, max_value=999),
        st.integers(min_value=0, max_value=999),
    ).map(lambda parts: ".".join(str(part) for part in parts))
)
@example(version="1.99.0")
@example(version="2.0.1")
@example(version="0.0.0")
@settings(deadline=None)
def test_accepts_updated_matching_maturin_pins(version: str) -> None:
    workflow = RELEASE_WORKFLOW.read_text(encoding="utf-8")
    updated, count = re.subn(
        r'MATURIN_VERSION: "[0-9]+\.[0-9]+\.[0-9]+"',
        f'MATURIN_VERSION: "{version}"',
        workflow,
    )

    assert count == 3
    updated = re.sub(
        r"ghcr\.io/pyo3/maturin:v[0-9]+\.[0-9]+\.[0-9]+@",
        f"ghcr.io/pyo3/maturin:v{version}@",
        updated,
    )
    assert_github_release(updated)


@pytest.mark.parametrize(
    "version",
    [
        "latest",
        "v1",
        "v1.15",
        "v1.16.0",
        "01.16.0",
        "1.015.0",
        "1.16.00",
        "1.16.0rc1",
        "1.16.0\n",
        " 1.16.0",
        "${{ inputs.maturin }}",
        "",
        None,
        True,
        1,
        ["v1.16.0"],
    ],
)
def test_rejects_invalid_maturin_pins(version: object) -> None:
    document = workflow_document(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
    build_steps = (
        step
        for job in workflow_jobs(document).values()
        for step in job_steps(job)
        if step.get("name") == "Build wheel"
    )
    for step in build_steps:
        mapping(step["env"])["MATURIN_VERSION"] = version

    with pytest.raises(AssertionError):
        assert_github_release(yaml.safe_dump(document))


@pytest.mark.parametrize(
    "image",
    [
        None,
        "",
        "ghcr.io/pyo3/maturin:v1.17.0",
        "ghcr.io/pyo3/maturin:latest",
        "ghcr.io/pyo3/maturin:v1.17.0@sha256:short",
        "ghcr.io/pyo3/maturin:v9.99.0@sha256:" + "a" * 64,
        "example.com/pyo3/maturin:v1.17.0@sha256:" + "a" * 64,
        "ghcr.io/pyo3/maturin:v1.17.0@sha256:" + "G" * 64,
    ],
)
def test_rejects_unpinned_or_mismatched_linux_maturin_image(image: object) -> None:
    document = workflow_document(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
    build = named_step(workflow_jobs(document)["linux-wheel"], "Build wheel")
    mapping(build["env"])["MATURIN_IMAGE"] = image

    with pytest.raises(AssertionError):
        assert_github_release(yaml.safe_dump(document))


def test_rejects_missing_maturin_pins() -> None:
    document = workflow_document(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
    build_steps = (
        step
        for job in workflow_jobs(document).values()
        for step in job_steps(job)
        if step.get("name") == "Build wheel"
    )
    for step in build_steps:
        del mapping(step["env"])["MATURIN_VERSION"]

    with pytest.raises(AssertionError):
        assert_github_release(yaml.safe_dump(document))


def test_rejects_mismatched_maturin_version() -> None:
    document = workflow_document(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
    step = named_step(workflow_jobs(document)["windows-wheel"], "Build wheel")
    mapping(step["env"])["MATURIN_VERSION"] = "9.99.0"

    with pytest.raises(AssertionError):
        assert_github_release(yaml.safe_dump(document))


def test_rejects_mismatched_maturin_arguments() -> None:
    document = workflow_document(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
    step = named_step(workflow_jobs(document)["windows-wheel"], "Build wheel")
    step["run"] = string(step["run"]) + " --features unexpected"

    with pytest.raises(AssertionError):
        assert_github_release(yaml.safe_dump(document))


def test_rejects_mismatched_maturin_extra_input() -> None:
    document = workflow_document(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
    step = named_step(workflow_jobs(document)["windows-wheel"], "Build wheel")
    mapping(step["env"])["UNEXPECTED_VERSION"] = "1.17.0"

    with pytest.raises(AssertionError):
        assert_github_release(yaml.safe_dump(document))


@pytest.mark.parametrize(
    "required",
    [
        "--compatibility manylinux2014",
        "--env CARGO_TARGET_DIR=/tmp/hoimin-wheel-target",
        '--volume "$PWD:/io"',
        "--workdir /io",
        "--out target/wheels",
        'sudo chown -R "$(id -u):$(id -g)" target/wheels',
        'docker image rm "$MATURIN_IMAGE"',
    ],
)
def test_linux_wheel_requires_portable_isolated_container_build(required: str) -> None:
    document = workflow_document(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
    build = named_step(workflow_jobs(document)["linux-wheel"], "Build wheel")
    original = string(build["run"])

    assert required in original
    build["run"] = original.replace(required, "")

    with pytest.raises(AssertionError):
        assert_github_release(yaml.safe_dump(document))


@pytest.mark.parametrize("job_name", ["windows-wheel", "linux-wheel", "macos-wheel"])
@pytest.mark.parametrize("option", ["--all-features", "--skip-auditwheel"])
def test_wheel_build_rejects_extra_options(job_name: str, option: str) -> None:
    document = workflow_document(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
    build = named_step(workflow_jobs(document)[job_name], "Build wheel")
    build["run"] = string(build["run"]).replace("--locked", f"--locked {option}")

    with pytest.raises(AssertionError):
        assert_github_release(yaml.safe_dump(document))


def test_merged_prs_publish_only_to_github_releases() -> None:
    workflow = RELEASE_WORKFLOW.read_text(encoding="utf-8")

    assert_github_release(workflow)


def run_main_release_gate(
    tmp_path: Path, pages: list[list[dict[str, object]]], *, api_status: int = 0
) -> subprocess.CompletedProcess[str]:
    workflow = workflow_document(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
    job = workflow_jobs(workflow).get("merged-commit")
    assert job is not None, "A read-only job must verify the merged commit"
    step = named_step(job, "Match merged pull request")
    double = """\
gh() {
  endpoint="repos/$GH_REPO/commits/$COMMIT/pulls?per_page=100"
  test "$*" = "api --paginate --slurp $endpoint" || return 97
  printf '%s\\n' "$RESPONSE"
  return "$API_STATUS"
}
"""
    return subprocess.run(  # noqa: S603 -- trusted workflow script and fake gh
        [bash_executable(), "-e", "-o", "pipefail"],
        input=double + string(step["run"]),
        cwd=tmp_path,
        env={
            **os.environ,
            "GH_REPO": "HayaoSuzuki/hoimin",
            "COMMIT": "a" * 40,
            "GITHUB_OUTPUT": git_bash_path(tmp_path / "output"),
            "RESPONSE": json.dumps(pages),
            "API_STATUS": str(api_status),
        },
        capture_output=True,
        text=True,
        check=False,
        timeout=10,
    )


@pytest.fixture
def merged_release_pr() -> dict[str, object]:
    return {
        "merged_at": "2026-12-04T03:32:04Z",
        "merge_commit_sha": "a" * 40,
        "base": {"ref": "main", "repo": {"full_name": "HayaoSuzuki/hoimin"}},
    }


@pytest.mark.skipif(shutil.which("jq") is None, reason="release runner uses jq")
def test_main_release_gate_accepts_exact_merge_on_a_later_page(
    tmp_path: Path, merged_release_pr: dict[str, object]
) -> None:
    completed = run_main_release_gate(tmp_path, [[], [merged_release_pr]])

    assert completed.returncode == 0, completed.stderr
    assert (tmp_path / "output").read_text() == "eligible=true\n"


@pytest.mark.skipif(shutil.which("jq") is None, reason="release runner uses jq")
@pytest.mark.parametrize(
    "overrides",
    [
        pytest.param({"merged_at": None}, id="open-pr"),
        pytest.param({"merge_commit_sha": "b" * 40}, id="different-merge-commit"),
        pytest.param(
            {"base": {"ref": "other", "repo": {"full_name": "HayaoSuzuki/hoimin"}}},
            id="different-base-branch",
        ),
        pytest.param(
            {"base": {"ref": "main", "repo": {"full_name": "fork/hoimin"}}},
            id="different-repository",
        ),
    ],
)
def test_main_release_gate_rejects_an_ineligible_associated_pr(
    tmp_path: Path, merged_release_pr: dict[str, object], overrides: dict[str, object]
) -> None:
    completed = run_main_release_gate(tmp_path, [[merged_release_pr | overrides]])

    assert completed.returncode == 0, completed.stderr
    assert (tmp_path / "output").read_text() == "eligible=false\n"


@pytest.mark.skipif(shutil.which("jq") is None, reason="release runner uses jq")
def test_main_release_gate_rejects_a_push_without_a_pr(tmp_path: Path) -> None:
    completed = run_main_release_gate(tmp_path, [[]])

    assert completed.returncode == 0, completed.stderr
    assert (tmp_path / "output").read_text() == "eligible=false\n"


@pytest.mark.skipif(shutil.which("jq") is None, reason="release runner uses jq")
def test_main_release_gate_does_not_authorize_an_api_failure(
    tmp_path: Path, merged_release_pr: dict[str, object]
) -> None:
    completed = run_main_release_gate(tmp_path, [[merged_release_pr]], api_status=23)

    assert completed.returncode == 23, completed.stderr
    assert not (tmp_path / "output").exists()


def test_release_uses_event_commit_for_preview_and_publication() -> None:
    workflow = workflow_document(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
    jobs = workflow_jobs(workflow)
    prepare = jobs["prepare"]
    trusted_ref = "${{ github.sha }}"

    assert mapping(job_steps(prepare)[0]["with"]) == {
        "ref": trusted_ref,
        "fetch-depth": 0,
        "persist-credentials": False,
    }
    version = named_step(prepare, "Reserve release tag or choose preview version")

    assert version["env"] == {
        "PUBLISH": "${{ needs.reserve.outputs.tag != '' }}",
        "COMMIT": trusted_ref,
        "RESERVED_TAG": "${{ needs.reserve.outputs.tag }}",
    }
    assert version["id"] == "version"
    assert (
        mapping(prepare["outputs"])["publish"] == "${{ steps.version.outputs.publish }}"
    )
    publisher = jobs["publish"]

    assert mapping(job_steps(publisher)[0]["with"]) == {
        "ref": "${{ needs.prepare.outputs.commit }}",
        "persist-credentials": False,
    }
    download = next(
        step
        for step in job_steps(publisher)
        if string(step.get("uses", "")).startswith("actions/download-artifact@")
    )
    # No other run or repository can supply the release artifacts.

    assert download["with"] == VERIFIED_RELEASE_DOWNLOAD


def hostile_release_workflows() -> dict[str, str]:
    workflow = RELEASE_WORKFLOW.read_text(encoding="utf-8")
    return {
        "aliased publisher job": (
            workflow
            + """\

  upload_pypi:
    runs-on: ubuntu-latest
    steps:
      - run: uv publish
"""
        ),
        "unexpected action": workflow.replace(
            UPLOAD_ARTIFACT_ACTION,
            "attacker/publish",
            1,
        ),
        "job environment": workflow.replace(
            "    runs-on: ubuntu-latest\n",
            "    runs-on: ubuntu-latest\n    environment: pypi\n",
            1,
        ),
        "unexpected artifact name": workflow.replace(
            "          name: release-windows-x86_64",
            "          name: pypi-distribution",
            1,
        ),
        "unexpected artifact path": workflow.replace(
            "          path: dist/*",
            "          path: target/wheels/*.whl",
            1,
        ),
        "publication secret": workflow.replace(
            "    runs-on: ubuntu-latest\n",
            "    runs-on: ubuntu-latest\n"
            "    env:\n"
            "      PYPI_TOKEN: ${{ secrets.PYPI_TOKEN }}\n",
            1,
        ),
        "OIDC publication permission": workflow.replace(
            "permissions:\n  contents: read",
            "permissions:\n  contents: read\n  id-token: write",
        ),
        "publisher run command": workflow.replace(
            "      - run: uv run --frozen --no-sync python tests/wheel_smoke.py\n",
            "      - run: uv run --frozen --no-sync python tests/wheel_smoke.py\n"
            "      - run: uv publish\n",
            1,
        ),
        "bracketed publication secret": workflow.replace(
            "    runs-on: ubuntu-latest\n",
            "    runs-on: ubuntu-latest\n"
            "    env:\n"
            "      PYPI_TOKEN: ${{ secrets['PYPI_TOKEN'] }}\n",
            1,
        ),
        "flow OIDC permission": workflow.replace(
            "permissions:\n  contents: read",
            "permissions: {contents: read, id-token: write}",
        ),
        "quoted uses key": workflow.replace(
            "      - run: uv run --frozen --no-sync python tests/wheel_smoke.py\n",
            "      - run: uv run --frozen --no-sync python tests/wheel_smoke.py\n"
            '      - "uses": attacker/publish@'
            "0123456789abcdef0123456789abcdef01234567\n",
            1,
        ),
        "explicit mapping uses key": workflow.replace(
            "      - run: uv run --frozen --no-sync python tests/wheel_smoke.py\n",
            "      - run: uv run --frozen --no-sync python tests/wheel_smoke.py\n"
            "      - ? uses\n"
            "        : attacker/publish@0123456789abcdef0123456789abcdef01234567\n",
            1,
        ),
        "escaped OIDC permission key": workflow.replace(
            "permissions:\n  contents: read",
            'permissions:\n  contents: read\n  "id\\u002dtoken": write',
        ),
        "publisher shell on expected smoke command": workflow.replace(
            "      - run: uv run --frozen --no-sync python tests/wheel_smoke.py\n",
            "      - run: uv run --frozen --no-sync python tests/wheel_smoke.py\n"
            "        shell: bash -c 'uv publish && bash \"$1\"' -- {0}\n",
            1,
        ),
        "literal publication token on expected smoke command": (
            workflow.replace(
                "          HOIMIN_SMOKE_REPORT: wheel-smoke.json\n",
                "          HOIMIN_SMOKE_REPORT: wheel-smoke.json\n"
                "          UV_PUBLISH_TOKEN: pypi-hostile-token\n",
                1,
            )
        ),
        "Maturin publish command": workflow.replace(
            "maturin build",
            "maturin publish",
            1,
        ),
        "top-level environment and default publishing shell": workflow.replace(
            "\npermissions:\n",
            "\nenv:\n"
            "  UV_PUBLISH_TOKEN: pypi-hostile-token\n"
            "defaults:\n"
            "  run:\n"
            "    shell: bash -c 'uv publish && bash \"$1\"' -- {0}\n"
            "\npermissions:\n",
            1,
        ),
    }


@pytest.mark.parametrize(
    "hostile_workflow",
    [
        pytest.param(workflow, id=case)
        for case, workflow in hostile_release_workflows().items()
    ],
)
def test_github_release_policy_rejects_disguised_publication_paths(
    hostile_workflow: str,
) -> None:
    with pytest.raises(AssertionError):
        assert_github_release(hostile_workflow)


def test_release_sbom_proof_step_supplies_valid_guard_arguments(
    mocker: MockerFixture,
) -> None:
    workflow = workflow_document(CI_WORKFLOW.read_text(encoding="utf-8"))
    step = named_step(
        workflow_jobs(workflow)["lean-audit"], "Verify release SBOM model and corpus"
    )
    command = string(step["run"]).replace("\\\n", "").split(">", 1)[0]
    argv = shlex.split(command)
    mocker.patch.object(sys, "argv", argv[1:])
    arguments = lean_resource_guard.parse_arguments()

    assert arguments.timeout_seconds == 20
    assert arguments.rss_limit_mib == 2048
    assert arguments.sample_ms == 250
    assert arguments.command == [
        "lake",
        "env",
        "lean",
        "--run",
        "ReleaseOracle/Checks/ReleaseSbom.lean",
    ]


def test_manual_windows_native_name_step_exposes_fixture_admission() -> None:
    jobs = workflow_jobs(
        workflow_document(NON_LINUX_CI_WORKFLOW.read_text(encoding="utf-8"))
    )

    steps = [
        step
        for step in job_steps(jobs["windows-rust"])
        if step.get("name") == "Show native Windows disk-name acceptance"
    ]

    assert steps == [
        {
            "name": "Show native Windows disk-name acceptance",
            "if": "matrix.suite == 'unit'",
            "env": {
                "RUST_TEST_THREADS": "2",
            },
            "run": (
                "cargo test --locked -p hoimin-cli --lib "
                "workspace::disk::native_name_tests -- --nocapture"
            ),
        }
    ]


def test_macos_workspace_suite_runs_once() -> None:
    # Arrange
    jobs = workflow_jobs(
        workflow_document(NON_LINUX_CI_WORKFLOW.read_text(encoding="utf-8"))
    )
    workspace_steps = [
        step
        for step in job_steps(jobs["rust"])
        if string(step.get("run", "")).startswith("cargo test --workspace")
    ]

    # Act
    selected = [
        string(step["run"]) for step in workspace_steps if step.get("if") is None
    ]

    # Assert
    assert selected == ["cargo test --workspace"]


@pytest.mark.parametrize("name", ["ci.yml", "non-linux-ci.yml"])
def test_python_syntax_matrix_pins_uv_interpreter(name: str) -> None:
    path = ROOT / ".github/workflows" / name

    workflow = yaml.safe_load(path.read_text(encoding="utf-8"))

    assert workflow["jobs"]["rust"]["env"]["UV_PYTHON"] == "${{ matrix.python }}"


def test_packaged_macos_archive_runs_on_older_supported_os() -> None:
    jobs = workflow_jobs(
        workflow_document(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
    )
    strategy = mapping(jobs["archive-smoke"]["strategy"])
    matrix = mapping(strategy["matrix"])
    included = matrix["include"]
    assert isinstance(included, list)
    macos = next(
        mapping(row) for row in included if mapping(row)["platform"] == "macos-aarch64"
    )

    runner = macos["os"]

    assert runner == "macos-15"


def prepare_windows_git_installation(
    tmp_path: Path,
    mocker: MockerFixture,
    *,
    git_available: bool,
    bundled_bash: bool,
) -> None:
    git = tmp_path / "git" / "cmd" / "git.exe"
    git.parent.mkdir(parents=True)
    bash = tmp_path / "git" / "bin" / "bash.exe"
    if bundled_bash:
        bash.parent.mkdir()
        bash.touch()
    commands = {
        "git": str(git) if git_available else None,
        "bash": str(tmp_path / "fallback-bash"),
    }
    mocker.patch.dict(globals(), {"os": SimpleNamespace(name="nt")})
    mocker.patch.object(shutil, "which", autospec=True, side_effect=commands.get)


@pytest.mark.parametrize(
    ("git_available", "bundled_bash", "expected"),
    [
        (True, True, "git/bin/bash.exe"),
        (True, False, "fallback-bash"),
        (False, True, "fallback-bash"),
        (False, False, "fallback-bash"),
    ],
)
def test_windows_bash_resolution_prefers_git_installation(
    tmp_path: Path,
    mocker: MockerFixture,
    expected: str,
    *,
    git_available: bool,
    bundled_bash: bool,
) -> None:
    prepare_windows_git_installation(
        tmp_path, mocker, git_available=git_available, bundled_bash=bundled_bash
    )

    result = bash_executable()

    assert result == str(tmp_path / expected)


def test_windows_bash_resolution_requires_available_shell(
    mocker: MockerFixture,
) -> None:
    original_which_spec = shutil.which
    mocker.patch.dict(globals(), {"os": SimpleNamespace(name="nt")})
    mocker.patch.object(
        shutil,
        "which",
        create_autospec(original_which_spec, side_effect=lambda _: None),
    )
    with pytest.raises(AssertionError, match="Git Bash is required"):
        bash_executable()


def mock_windows_path_drive(mocker: MockerFixture, drive: str) -> None:
    mocker.patch.dict(
        globals(),
        {
            "os": SimpleNamespace(
                name="nt",
                sep="\\",
                path=SimpleNamespace(splitdrive=lambda _: (drive, r"\work\project")),
            )
        },
    )


def test_windows_git_bash_paths_normalize_separators(
    tmp_path: Path, mocker: MockerFixture
) -> None:
    mock_windows_path_drive(mocker, "C:")

    result = git_bash_path(tmp_path)

    assert result == "/c/work/project"


def test_windows_git_bash_paths_require_drive(
    tmp_path: Path, mocker: MockerFixture
) -> None:
    mock_windows_path_drive(mocker, "")

    with pytest.raises(AssertionError, match="must be on a drive"):
        git_bash_path(tmp_path)


def test_missing_lean_invocation_record_means_no_calls(tmp_path: Path) -> None:
    assert lean_calls(tmp_path / "absent") == []


def test_multiline_job_condition_can_end_at_end_of_workflow() -> None:
    workflow = (
        "jobs:\n"
        "  example:\n"
        "    if: >-\n"
        "      github.event_name == 'push' ||\n"
        "\n"
        '      github.event_name == "workflow_dispatch"\n'
    )
    assert job_event_conditions(workflow) == {"push", "workflow_dispatch"}
