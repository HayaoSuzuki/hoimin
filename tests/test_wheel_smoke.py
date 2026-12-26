import hashlib
import io
import json
import os
import re
import subprocess
import sys
import tomllib
import zipfile
from compression import zstd
from pathlib import Path
from types import SimpleNamespace
from typing import cast
from unittest.mock import Mock, create_autospec

import pytest
import wheel_smoke
from hypothesis import given
from hypothesis import strategies as st
from packaging.specifiers import SpecifierSet
from packaging.tags import Tag
from packaging.version import Version
from pytest_mock import MockerFixture
from wheel_smoke import (
    COMMAND_TIMEOUT_SECONDS,
    WheelMetadata,
    assert_help_hides_python_option,
    assert_mutation_result,
    environment_hoimin,
    environment_python,
    exercise_cli,
    is_compatible_wheel,
    isolated_environment,
    main,
    run,
    select_compatible_wheel,
    validate_wheel_metadata,
    wheel_metadata,
    wheel_path,
    write_fixture,
)

LINUX_RUNTIME_TAGS = frozenset(
    {
        Tag("cp314", "cp314", "manylinux_2_17_x86_64"),
        Tag("cp314", "abi3", "manylinux_2_17_x86_64"),
    }
)
WINDOWS_RUNTIME_TAGS = frozenset({Tag("cp314", "cp314", "win_amd64")})
MACOS_RUNTIME_TAGS = frozenset({Tag("cp314", "cp314", "macosx_11_0_arm64")})


def runtime_tags_for(system: str) -> frozenset[Tag]:
    tags = {
        "linux": LINUX_RUNTIME_TAGS,
        "win32": WINDOWS_RUNTIME_TAGS,
        "darwin": MACOS_RUNTIME_TAGS,
    }
    return tags.get(system, frozenset[Tag]())


@pytest.mark.parametrize(
    "job",
    [
        pytest.param("quality", id="quality"),
        pytest.param("wheel-smoke", id="wheel-smoke"),
    ],
)
def test_windows_quality_and_wheel_smoke_remain_in_manual_ci(job: str) -> None:
    repository_root = Path(__file__).resolve().parents[1]
    manual_ci = (repository_root / ".github/workflows/non-linux-ci.yml").read_text(
        encoding="utf-8"
    )
    section = re.search(
        rf"(?ms)^  {re.escape(job)}:\n(?P<body>.*?)(?=^  \S|\Z)", manual_ci
    )

    assert section is not None
    assert "windows-latest" in section.group("body")


def test_documentation_requires_build_before_standalone_smoke() -> None:
    repository_root = Path(__file__).resolve().parents[1]
    development = (
        repository_root / "docs/development/guides/contributing.md"
    ).read_text(encoding="utf-8")
    releases = (repository_root / "docs/development/releases/index.md").read_text(
        encoding="utf-8"
    )
    development_build_command = "uvx maturin==1.17.0 build --release --locked"
    release_build_command = "uv run maturin build --release"
    development_smoke = "uv run --frozen --no-sync python tests/wheel_smoke.py"
    release_smoke = "uv run --frozen --no-sync python tests/wheel_smoke.py"

    assert "must build a release wheel first" in " ".join(development.split())
    assert development.index(development_build_command) < development.index(
        development_smoke
    )
    assert releases.index(release_build_command) < releases.index(release_smoke)


def test_standalone_script_rejects_an_empty_wheel_directory(tmp_path: Path) -> None:
    repository_root = Path(__file__).resolve().parents[1]
    source = repository_root / "tests/wheel_smoke.py"
    temporary_root = tmp_path
    tests = temporary_root / "tests"
    tests.mkdir()
    script = tests / "wheel_smoke.py"
    script.write_bytes(source.read_bytes())
    environment = os.environ.copy()
    environment.pop("HOIMIN_WHEEL", None)

    # Execute an unchanged copy of the repository smoke helper.
    completed = subprocess.run(  # noqa: S603
        [sys.executable, str(script)],
        cwd=temporary_root,
        env=environment,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )

    assert completed.returncode != 0
    assert "build a wheel first" in completed.stderr
    assert not (temporary_root / "target/wheels").exists()


@pytest.mark.parametrize(
    ("filename", "system", "machine", "expected"),
    [
        pytest.param(
            "hoimin-0.1.0-cp314-cp314-manylinux_2_17_x86_64.whl",
            "linux",
            "x86_64",
            True,
            id="Linux accepts x86_64",
        ),
        pytest.param(
            "hoimin-0.1.0-cp314-cp314-win_amd64.whl",
            "linux",
            "x86_64",
            False,
            id="Linux rejects Windows",
        ),
        pytest.param(
            "hoimin-0.1.0-cp314-cp314-macosx_14_0_x86_64.whl",
            "linux",
            "x86_64",
            False,
            id="Linux rejects macOS x86_64",
        ),
        pytest.param(
            "hoimin-0.1.0-cp313-cp313-manylinux_2_17_x86_64.whl",
            "linux",
            "x86_64",
            False,
            id="Linux rejects a wheel for another Python ABI",
        ),
        pytest.param(
            "hoimin-0.1.0-cp314-cp314-musllinux_1_2_x86_64.whl",
            "linux",
            "x86_64",
            False,
            id="Linux rejects musllinux on a glibc runtime",
        ),
        pytest.param(
            "hoimin-0.1.0-cp314-cp314-manylinux_2_99_x86_64.whl",
            "linux",
            "x86_64",
            False,
            id="Linux rejects a newer unsupported manylinux baseline",
        ),
        pytest.param(
            "hoimin-0.1.0-cp314-cp314-win_amd64.whl",
            "win32",
            "amd64",
            True,
            id="Windows accepts amd64",
        ),
        pytest.param(
            "hoimin-0.1.0-cp314-cp314-manylinux_2_17_x86_64.whl",
            "win32",
            "amd64",
            False,
            id="Windows rejects Linux",
        ),
        pytest.param(
            "hoimin-0.1.0-cp314-cp314-macosx_11_0_arm64.whl",
            "darwin",
            "arm64",
            True,
            id="macOS arm64 accepts arm64",
        ),
        pytest.param(
            "hoimin-0.1.0-cp314-cp314-macosx_11_0_universal2.whl",
            "darwin",
            "arm64",
            False,
            id="macOS arm64 rejects universal2",
        ),
        pytest.param(
            "hoimin-0.1.0-cp314-cp314-macosx_99_0_arm64.whl",
            "darwin",
            "arm64",
            False,
            id="macOS rejects a newer unsupported deployment target",
        ),
        pytest.param(
            "hoimin-0.1.0-cp314-cp314-macosx_11_0_arm64.whl",
            "darwin",
            "x86_64",
            False,
            id="macOS Intel rejects arm64",
        ),
        pytest.param(
            "hoimin-0.1.0-cp314-cp314-manylinux_2_17_x86_64.whl",
            "freebsd",
            "x86_64",
            False,
            id="unknown system rejects all",
        ),
        pytest.param(
            "hoimin-any_x86_64.whl",
            "linux",
            "x86_64",
            False,
            id="malformed filename fails closed",
        ),
    ],
)
def test_compatibility_cases(
    filename: str, system: str, machine: str, *, expected: bool
) -> None:
    wheel = Path(filename)

    actual = is_compatible_wheel(
        wheel, system, machine, supported_tags=runtime_tags_for(system)
    )

    assert actual is expected


def test_selects_the_expected_semantic_version() -> None:
    wheels = [
        Path("invalid.whl"),
        Path("hoimin-0.9.0-cp314-cp314-manylinux_2_17_x86_64.whl"),
        Path("hoimin-0.10.0-cp314-cp314-manylinux_2_17_x86_64.whl"),
        Path("hoimin-0.10.0-cp314-cp314-win_amd64.whl"),
    ]

    actual = select_compatible_wheel(
        wheels,
        system="linux",
        machine="x86_64",
        expected_name="hoimin",
        expected_version="0.10.0",
        supported_tags=LINUX_RUNTIME_TAGS,
    )

    assert actual == Path("hoimin-0.10.0-cp314-cp314-manylinux_2_17_x86_64.whl")


def test_rejects_a_candidate_list_without_a_compatible_wheel() -> None:
    wheels = [Path("hoimin-0.1.0-cp314-cp314-win_amd64.whl")]

    with pytest.raises(AssertionError, match="no current compatible wheel"):
        select_compatible_wheel(
            wheels,
            system="linux",
            machine="x86_64",
            expected_name="hoimin",
            expected_version="0.1.0",
            supported_tags=LINUX_RUNTIME_TAGS,
        )


def test_rejects_stale_compatible_wheels() -> None:
    wheels = [Path("hoimin-0.9.0-cp314-cp314-manylinux_2_17_x86_64.whl")]

    with pytest.raises(AssertionError, match="no current compatible wheel"):
        select_compatible_wheel(
            wheels,
            system="linux",
            machine="x86_64",
            expected_name="hoimin",
            expected_version="0.10.0",
            supported_tags=LINUX_RUNTIME_TAGS,
        )


def test_rejects_ambiguous_current_compatible_wheels() -> None:
    wheels = [
        Path("hoimin-0.1.0-cp314-cp314-manylinux_2_17_x86_64.whl"),
        Path("hoimin-0.1.0-cp314-abi3-manylinux_2_17_x86_64.whl"),
    ]

    with pytest.raises(AssertionError, match="multiple current compatible wheels"):
        select_compatible_wheel(
            wheels,
            system="linux",
            machine="x86_64",
            expected_name="hoimin",
            expected_version="0.1.0",
            supported_tags=LINUX_RUNTIME_TAGS,
        )


@pytest.fixture
def wheel_project(tmp_path: Path, mocker: MockerFixture) -> None:
    (tmp_path / "pyproject.toml").write_text(
        '[project]\nname = "hoimin"\nversion = "0.1.0"\n', encoding="utf-8"
    )
    mocker.patch("wheel_smoke.REPOSITORY_ROOT", tmp_path)


@pytest.mark.usefixtures("wheel_project")
def test_uses_the_explicit_wheel_override(tmp_path: Path) -> None:
    override = tmp_path / "hoimin-0.1.0-cp314-cp314-manylinux_2_17_x86_64.whl"
    override.touch()

    actual = wheel_path(
        environment={"HOIMIN_WHEEL": str(override)},
        wheel_directory=tmp_path / "wheels",
        system="linux",
        machine="x86_64",
        supported_tags=LINUX_RUNTIME_TAGS,
    )

    assert actual == override.resolve()


@pytest.mark.usefixtures("wheel_project")
def test_rejects_a_stale_explicit_wheel_override(tmp_path: Path) -> None:
    override = tmp_path / "hoimin-0.9.0-cp314-cp314-manylinux_2_17_x86_64.whl"
    override.touch()

    with pytest.raises(AssertionError, match="no current compatible wheel"):
        wheel_path(
            environment={"HOIMIN_WHEEL": str(override)},
            wheel_directory=tmp_path / "wheels",
            system="linux",
            machine="x86_64",
            supported_tags=LINUX_RUNTIME_TAGS,
        )


def test_rejects_a_missing_explicit_wheel_override(tmp_path: Path) -> None:
    missing = tmp_path / "missing.whl"

    with pytest.raises(AssertionError, match="HOIMIN_WHEEL does not exist"):
        wheel_path(
            environment={"HOIMIN_WHEEL": str(missing)},
            wheel_directory=tmp_path,
            system="linux",
            machine="x86_64",
        )


def test_rejects_an_empty_wheel_directory(tmp_path: Path) -> None:
    wheel_directory = tmp_path

    with pytest.raises(AssertionError, match="build a wheel first"):
        wheel_path(
            environment={},
            wheel_directory=wheel_directory,
            system="linux",
            machine="x86_64",
        )


@pytest.mark.usefixtures("wheel_project")
def test_discovers_the_current_compatible_wheel(tmp_path: Path) -> None:
    wheel_directory = tmp_path
    stale = wheel_directory / "hoimin-0.0.9-cp314-cp314-manylinux_2_17_x86_64.whl"
    current = wheel_directory / "hoimin-0.1.0-cp314-cp314-manylinux_2_17_x86_64.whl"
    incompatible = wheel_directory / "hoimin-0.1.0-cp314-cp314-win_amd64.whl"
    stale.touch()
    current.touch()
    incompatible.touch()

    actual = wheel_path(
        environment={},
        wheel_directory=wheel_directory,
        system="linux",
        machine="x86_64",
        supported_tags=LINUX_RUNTIME_TAGS,
    )

    assert actual == current


def test_reads_the_single_metadata_member(tmp_path: Path) -> None:
    wheel = tmp_path / "hoimin.whl"
    text = (
        "Requires-Python: >=3.14, <3.16\n"
        "License-Expression: Elastic-2.0\n"
        "Project-URL: Changelog, https://github.com/HayaoSuzuki/hoimin/releases\n"
        "Project-URL: Issues, https://github.com/HayaoSuzuki/hoimin/issues\n"
        "Project-URL: Repository, https://github.com/HayaoSuzuki/hoimin\n"
    )
    with zipfile.ZipFile(wheel, "w") as archive:
        archive.writestr("hoimin-0.1.0.dist-info/METADATA", text)

    actual = wheel_metadata(wheel)

    assert actual == WheelMetadata(
        requires_python=">=3.14, <3.16",
        requires_dist=None,
        license_expression="Elastic-2.0",
        project_urls=[
            "Changelog, https://github.com/HayaoSuzuki/hoimin/releases",
            "Issues, https://github.com/HayaoSuzuki/hoimin/issues",
            "Repository, https://github.com/HayaoSuzuki/hoimin",
        ],
    )


def test_rejects_an_archive_without_metadata(tmp_path: Path) -> None:
    wheel = tmp_path / "hoimin.whl"
    with zipfile.ZipFile(wheel, "w"):
        pass

    with pytest.raises(AssertionError, match="expected exactly one METADATA"):
        wheel_metadata(wheel)


def test_rejects_an_archive_with_multiple_metadata_members(tmp_path: Path) -> None:
    wheel = tmp_path / "hoimin.whl"
    with zipfile.ZipFile(wheel, "w") as archive:
        archive.writestr("one.dist-info/METADATA", "License-Expression: Elastic-2.0\n")
        archive.writestr("two.dist-info/METADATA", "License-Expression: Elastic-2.0\n")

    with pytest.raises(AssertionError, match="expected exactly one METADATA"):
        wheel_metadata(wheel)


def test_accepts_the_expected_metadata() -> None:
    metadata = WheelMetadata(
        requires_python=">=3.14, <3.16",
        requires_dist=None,
        license_expression="Elastic-2.0",
        project_urls=[
            "Changelog, https://github.com/HayaoSuzuki/hoimin/releases",
            "Issues, https://github.com/HayaoSuzuki/hoimin/issues",
            "Repository, https://github.com/HayaoSuzuki/hoimin",
        ],
    )

    actual = validate_wheel_metadata(metadata)

    assert actual is None


@pytest.mark.parametrize(
    ("field", "metadata"),
    [
        pytest.param(
            "Requires-Python",
            WheelMetadata(
                requires_python=">=3.13,<3.16",
                requires_dist=None,
                license_expression="Elastic-2.0",
                project_urls=[
                    "Changelog, https://github.com/HayaoSuzuki/hoimin/releases",
                    "Issues, https://github.com/HayaoSuzuki/hoimin/issues",
                    "Repository, https://github.com/HayaoSuzuki/hoimin",
                ],
            ),
            id="Requires-Python",
        ),
        pytest.param(
            "Requires-Dist",
            WheelMetadata(
                requires_python=">=3.14,<3.16",
                requires_dist=["pytest"],
                license_expression="Elastic-2.0",
                project_urls=[
                    "Changelog, https://github.com/HayaoSuzuki/hoimin/releases",
                    "Issues, https://github.com/HayaoSuzuki/hoimin/issues",
                    "Repository, https://github.com/HayaoSuzuki/hoimin",
                ],
            ),
            id="Requires-Dist",
        ),
        pytest.param(
            "License-Expression",
            WheelMetadata(
                requires_python=">=3.14,<3.16",
                requires_dist=None,
                license_expression="MIT",
                project_urls=[
                    "Changelog, https://github.com/HayaoSuzuki/hoimin/releases",
                    "Issues, https://github.com/HayaoSuzuki/hoimin/issues",
                    "Repository, https://github.com/HayaoSuzuki/hoimin",
                ],
            ),
            id="License-Expression",
        ),
        pytest.param(
            "Project-URL",
            WheelMetadata(
                requires_python=">=3.14,<3.16",
                requires_dist=None,
                license_expression="Elastic-2.0",
                project_urls=["Repository, https://github.com/tokyogas-tech/hoimin"],
            ),
            id="Project-URL",
        ),
    ],
)
def test_rejects_each_unexpected_metadata_field(
    field: str, metadata: WheelMetadata
) -> None:
    with pytest.raises(AssertionError, match=field):
        validate_wheel_metadata(metadata)


def test_isolated_environment_removes_python_import_state() -> None:
    source = {
        "KEEP": "value",
        "PYTHONHOME": "/python-home",
        "PYTHONPATH": "/checkout",
        "VIRTUAL_ENV": "/virtual-environment",
    }

    actual = isolated_environment(source)

    assert actual == {"KEEP": "value", "PYTHONNOUSERSITE": "1"}


@pytest.mark.parametrize(
    ("is_windows", "expected"),
    [
        pytest.param(False, Path("environment/bin/python"), id="POSIX"),
        pytest.param(True, Path("environment/Scripts/python.exe"), id="Windows"),
    ],
)
def test_environment_python_paths(*, is_windows: bool, expected: Path) -> None:
    root = Path("environment")

    actual = environment_python(root, is_windows=is_windows)

    assert actual == expected


@pytest.mark.parametrize(
    ("is_windows", "expected"),
    [
        pytest.param(False, Path("environment/bin/hoimin"), id="POSIX"),
        pytest.param(True, Path("environment/Scripts/hoimin.exe"), id="Windows"),
    ],
)
def test_environment_hoimin_paths(*, is_windows: bool, expected: Path) -> None:
    root = Path("environment")

    actual = environment_hoimin(root, is_windows=is_windows)

    assert actual == expected


def test_write_fixture_creates_the_expected_project(tmp_path: Path) -> None:
    root = tmp_path / "project"

    target = write_fixture(root)

    assert target == root / "src" / "calc.py"
    assert (root / "src" / "__init__.py").read_text() == ""
    assert target.read_text() == "def add(left, right):\n    return left + right\n"
    assert (
        (root / "tests" / "test_calc.py").read_text()
        == "from src.calc import add\n\n\ndef test_add():\n    assert add(2, 1) == 3\n"
    )


def test_run_returns_a_successful_completed_process(mocker: MockerFixture) -> None:
    argv = ["hoimin", "--version"]

    completed = subprocess.CompletedProcess(argv, 0, stdout="hoimin 0.1.0\n", stderr="")
    mocked_run = mocker.patch("wheel_smoke.subprocess.run", return_value=completed)

    actual = run(argv, cwd=Path("work"), env={"PYTHONNOUSERSITE": "1"})

    mocked_run.assert_called_once_with(
        argv,
        cwd=Path("work"),
        env={"PYTHONNOUSERSITE": "1"},
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        shell=False,
        timeout=COMMAND_TIMEOUT_SECONDS,
        check=False,
    )

    assert actual is completed


def test_run_reports_command_output_for_a_failure(mocker: MockerFixture) -> None:
    argv = ["hoimin", "run"]

    completed = subprocess.CompletedProcess(
        argv, 7, stdout="command output", stderr="command error"
    )
    mocker.patch("wheel_smoke.subprocess.run", return_value=completed)

    with pytest.raises(
        AssertionError,
        match=r"(?s)command failed \(7\): .*stdout:\ncommand output"
        r"\nstderr:\ncommand error",
    ):
        run(argv, cwd=Path("work"), env={})


@pytest.mark.parametrize(
    "completed",
    [
        pytest.param(
            subprocess.CompletedProcess(["hoimin"], 0, stdout="--python", stderr=""),
            id="stdout",
        ),
        pytest.param(
            subprocess.CompletedProcess(["hoimin"], 0, stdout="", stderr="--python"),
            id="stderr",
        ),
    ],
)
def test_help_output_rejects_the_python_option(
    completed: subprocess.CompletedProcess[str],
) -> None:
    with pytest.raises(AssertionError, match="--python"):
        assert_help_hides_python_option(completed)


@pytest.mark.parametrize(
    ("stdout", "stderr"),
    [("--python", ""), ("", "--python")],
    ids=["stdout", "stderr"],
)
def test_exercise_cli_rejects_exposed_python_option_before_mutation(
    tmp_path: Path, mocker: MockerFixture, stdout: str, stderr: str
) -> None:
    executable = Path(sys.executable).resolve()
    project = tmp_path / "fixture"
    runner = create_autospec(
        wheel_smoke.run,
        side_effect=[
            subprocess.CompletedProcess([], 0, "hoimin 1.2.3", ""),
            subprocess.CompletedProcess([], 0, stdout, stderr),
            subprocess.CompletedProcess(
                [],
                0,
                mutation_jsonl_output([executed_smoke_mutant({"Exit": 1}, "complete")]),
                "",
            ),
        ],
    )
    mocker.patch.object(wheel_smoke, "run", runner)

    with pytest.raises(AssertionError, match="--python"):
        exercise_cli(executable, Path(sys.executable), project, "1.2.3")

    assert runner.call_count == 2
    assert runner.call_args_list[0].args[0] == [str(executable), "--version"]
    assert runner.call_args_list[1].args[0] == [str(executable), "--help"]
    assert not (project / "src").exists()


def executed_smoke_mutant(
    termination: object, output_state: str, status: str = "killed"
) -> dict[str, object]:
    return {
        "outcome": {
            "executed": {
                "termination": termination,
                "output_state": output_state,
                "output": {"token": "smoke-output", "retained": 0, "observed": 0},
                "elapsed": {"secs": 0, "nanos": 1},
            }
        },
        "status": status,
    }


@given(exit_code=st.integers(min_value=-(2**31), max_value=2**31 - 1))
def test_mutation_result_accepts_complete_executed_exits(exit_code: int) -> None:
    status = "survived" if exit_code == 0 else "killed"
    output = mutation_jsonl_output(
        [executed_smoke_mutant({"Exit": exit_code}, "complete", status)]
    )

    actual = assert_mutation_result(output)

    assert actual is None


@pytest.mark.parametrize("status", ["killed", "survived"])
def test_mutation_result_accepts_conclusive_reused_outcomes(status: str) -> None:
    output = mutation_jsonl_output(
        [{"outcome": {"reused": {"status": status}}, "status": status}]
    )

    actual = assert_mutation_result(output)

    assert actual is None


@given(
    termination=st.one_of(
        st.integers(min_value=-(2**31), max_value=2**31 - 1).map(
            lambda code: {"Exit": code}
        ),
        st.sampled_from(["Timeout", "OutOfMemory", "ProcessLimit", "Cancelled"]),
    )
)
def test_mutation_result_rejects_close_timeout_outcomes(termination: object) -> None:
    output = mutation_jsonl_output(
        [executed_smoke_mutant(termination, "close_timed_out", "error")]
    )

    with pytest.raises(
        AssertionError, match="mutation run had no killed or survived mutant"
    ):
        assert_mutation_result(output)


@pytest.mark.parametrize(
    ("termination", "status"),
    [
        ("Timeout", "timeout"),
        ("OutOfMemory", "out_of_memory"),
        ("ProcessLimit", "process_limit"),
        ("Cancelled", "not_run"),
    ],
)
def test_mutation_result_rejects_complete_non_exit_outcomes(
    termination: str, status: str
) -> None:
    output = mutation_jsonl_output(
        [executed_smoke_mutant(termination, "complete", status)]
    )

    with pytest.raises(
        AssertionError, match="mutation run had no killed or survived mutant"
    ):
        assert_mutation_result(output)


def test_mutation_result_rejects_not_run() -> None:
    output = mutation_jsonl_output([{"outcome": "not_run", "status": "not_run"}])

    with pytest.raises(
        AssertionError, match="mutation run had no killed or survived mutant"
    ):
        assert_mutation_result(output)


def test_mutation_result_rejects_flat_legacy_status() -> None:
    output = mutation_jsonl_output([{"status": "killed"}])

    with pytest.raises(KeyError, match="outcome"):
        assert_mutation_result(output)


def test_mutation_result_rejects_an_empty_mutant_list() -> None:
    output = mutation_jsonl_output([])

    with pytest.raises(AssertionError, match="mutation run produced no mutants"):
        assert_mutation_result(output)


def mutation_jsonl_output(mutants: list[dict[str, object]]) -> str:
    statuses = (
        "killed",
        "survived",
        "timeout",
        "out_of_memory",
        "process_limit",
        "error",
        "not_run",
    )
    counts = {
        status: sum(mutant.get("status") == status for mutant in mutants)
        for status in statuses
    }
    decidable = counts["killed"] + counts["survived"]
    events: list[dict[str, object]] = [
        {
            "kind": "run_started",
            "resource_control": {"mode": "best_effort", "mechanism": "fixture"},
        },
        {
            "kind": "baseline_finished",
            "termination": {"Exit": 0},
            "elapsed_ms": 1,
            "resource_mode": "best_effort",
            "output": {"token": "spool", "retained": 1, "observed": 2},
        },
    ]
    for sequence, mutant in enumerate(mutants, start=1):
        mutant_id = f"fixture-{sequence}"
        events.extend(
            [
                {
                    "kind": "mutant_started",
                    "mutant_id": mutant_id,
                    "mutant_sequence": sequence,
                },
                {
                    "kind": "mutant_finished",
                    "candidate": {"id": mutant_id, "sequence": sequence},
                    "resource_mode": "best_effort",
                    **mutant,
                },
            ]
        )
    events.append(
        {
            "kind": "run_finished",
            "complete": True,
            "exit_code": 0,
            "counts": {
                **counts,
                "inconclusive": len(mutants) - decidable,
                "score": counts["killed"] / decidable if decidable else None,
            },
        }
    )
    return (
        "\n".join(
            json.dumps(
                {
                    **event,
                    "run_id": "fixture-run",
                    "schema_version": 10,
                    "sequence": sequence,
                }
            )
            for sequence, event in enumerate(events, start=1)
        )
        + "\n"
    )


@pytest.mark.parametrize(
    "problem", ["wrong_run", "duplicate_sequence", "missing_start"]
)
def test_mutation_result_rejects_mismatched_lifecycle(problem: str) -> None:
    records = [
        json.loads(line)
        for line in mutation_jsonl_output(
            [executed_smoke_mutant({"Exit": 1}, "complete")]
        ).splitlines()
    ]
    if problem == "wrong_run":
        records[-1]["run_id"] = "different-run"
    elif problem == "duplicate_sequence":
        records[-1]["sequence"] = records[-2]["sequence"]
    else:
        del records[2]
    with pytest.raises(AssertionError, match="smoke report lifecycle"):
        assert_mutation_result("\n".join(json.dumps(event) for event in records))


def test_mutation_result_accepts_default_jsonl_output() -> None:
    output = mutation_jsonl_output([executed_smoke_mutant({"Exit": 1}, "complete")])
    observed_result = assert_mutation_result(output)

    assert observed_result is None


@pytest.mark.parametrize(
    ("record", "field", "value", "error"),
    [
        (
            0,
            "resource_control",
            {"mode": {"best_effort": None}, "mechanism": "fixture"},
            "resource mode",
        ),
        (1, "output", ["spool", 1, 2], "output reference"),
        (1, "elapsed_ms", True, "baseline elapsed"),
        (1, "resource_mode", {"best_effort": None}, "resource mode"),
        (3, "resource_mode", {"best_effort": None}, "resource mode"),
    ],
)
def test_mutation_result_rejects_malformed_baseline_or_resource_evidence(
    record: int, field: str, value: object, error: str
) -> None:
    output = mutation_jsonl_output([executed_smoke_mutant({"Exit": 1}, "complete")])
    events = [json.loads(line) for line in output.splitlines()]
    events[record][field] = value

    with pytest.raises(AssertionError, match=error):
        assert_mutation_result("\n".join(json.dumps(event) for event in events))


def test_mutation_result_rejects_duplicate_candidate_object() -> None:
    output = mutation_jsonl_output([executed_smoke_mutant({"Exit": 1}, "complete")])
    duplicate = output.replace('"candidate": {', '"candidate": null, "candidate": {', 1)

    with pytest.raises(
        AssertionError, match="duplicate field in smoke report: 'candidate'"
    ):
        assert_mutation_result(duplicate)


@given(payload=st.binary(max_size=8192))
def test_saved_report_matches_exact_stdout_bytes(payload: bytes) -> None:
    # Arrange.
    archived = zstd.compress(payload)
    stream = io.BytesIO(archived)
    snapshot = io.BytesIO()

    # Act.
    result = wheel_smoke.assert_saved_report(stream, payload, snapshot=snapshot)

    # Assert.
    assert result is None
    assert snapshot.getvalue() == archived


@pytest.mark.parametrize("damage", ["plain", "truncated", "appended", "mismatch"])
def test_saved_report_requires_the_complete_expected_frame(damage: str) -> None:
    # Arrange.
    payload = b'{"kind":"run_finished"}\n'
    frame = zstd.compress(payload)
    archive = {
        "plain": payload,
        "truncated": frame[:-1],
        "appended": frame + zstd.compress(b""),
        "mismatch": zstd.compress(payload.upper()),
    }[damage]
    stream = io.BytesIO(archive)

    # Act and assert.
    with pytest.raises(AssertionError, match="saved report"):
        wheel_smoke.assert_saved_report(stream, payload)


@pytest.mark.parametrize("store_within_limit", [True, False])
def test_saved_report_snapshot_copies_only_bounded_chunks(
    monkeypatch: pytest.MonkeyPatch, *, store_within_limit: bool
) -> None:
    payload = bytes(range(64))
    archived = zstd.compress(payload)
    snapshot = io.BytesIO()
    limit = len(archived) if store_within_limit else len(payload)
    monkeypatch.setattr(wheel_smoke, "REPORT_BYTE_LIMIT", limit)
    monkeypatch.setattr(wheel_smoke, "REPORT_CHUNK_BYTES", 7)
    stream = io.BytesIO(archived)

    if store_within_limit:
        wheel_smoke.assert_saved_report(stream, payload, snapshot=snapshot)
        assert snapshot.getvalue() == archived
    else:
        with pytest.raises(
            AssertionError, match="saved report exceeds the stored limit"
        ):
            wheel_smoke.assert_saved_report(stream, payload, snapshot=snapshot)
        assert len(snapshot.getvalue()) <= limit


@pytest.mark.parametrize("stream", ["stdout", "stderr"])
def test_bounded_command_stops_on_either_output_stream(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, stream: str
) -> None:
    limit = 64 * 1024
    monkeypatch.setattr(wheel_smoke, "COMMAND_TIMEOUT_SECONDS", 4)
    program = (
        "import sys, time; "
        f"pipe = sys.{stream}.buffer; pipe.write(b'x' * {limit + 1}); pipe.flush(); "
        "time.sleep(30)"
    )
    with pytest.raises(AssertionError, match=rf"{stream} exceeds .*output limit"):
        run(
            [sys.executable, "-c", program],
            cwd=tmp_path,
            env=isolated_environment(os.environ),
            text=False,
            output_limit=limit,
        )


def test_bounded_command_keeps_exact_limit_bytes_on_each_stream(tmp_path: Path) -> None:
    repetitions = 512
    payload = bytes(range(256)) * repetitions
    program = (
        f"import sys; data = bytes(range(256)) * {repetitions}; "
        "sys.stdout.buffer.write(data); sys.stderr.buffer.write(data[::-1])"
    )
    completed = run(
        [sys.executable, "-c", program],
        cwd=tmp_path,
        env=isolated_environment(os.environ),
        text=False,
        output_limit=len(payload),
    )
    assert completed.stdout == payload
    assert completed.stderr == payload[::-1]


def test_bounded_command_still_reports_a_timeout(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(wheel_smoke, "COMMAND_TIMEOUT_SECONDS", 0.25)
    with pytest.raises(subprocess.TimeoutExpired):
        run(
            [sys.executable, "-c", "import time; time.sleep(30)"],
            cwd=tmp_path,
            env=isolated_environment(os.environ),
            text=False,
            output_limit=1024,
        )


def test_bounded_command_preserves_failure_diagnostics(tmp_path: Path) -> None:
    program = (
        "import sys; print('stdout detail'); "
        "print('stderr detail', file=sys.stderr); sys.exit(3)"
    )
    with pytest.raises(AssertionError, match=r"command failed \(3\)") as error:
        run(
            [sys.executable, "-c", program],
            cwd=tmp_path,
            env=isolated_environment(os.environ),
            text=False,
            output_limit=1024,
        )
    assert "stdout detail" in str(error.value)
    assert "stderr detail" in str(error.value)


def test_bounded_command_renders_only_failure_previews(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(wheel_smoke, "DIAGNOSTIC_PREVIEW_LIMIT", 64, raising=False)
    limit = 1024 * 1024
    program = (
        "import sys; "
        f"body = bytes({limit - 8}); "
        "sys.stdout.buffer.write(b'HEAD' + body + b'TAIL'); "
        "sys.stderr.buffer.write(b'OPEN' + body + b'STOP'); sys.exit(3)"
    )
    with pytest.raises(AssertionError, match=r"command failed \(3\)") as error:
        run(
            [sys.executable, "-c", program],
            cwd=tmp_path,
            env=isolated_environment(os.environ),
            text=False,
            output_limit=limit,
        )
    rendered = str(error.value)
    assert len(rendered) < 1024
    stdout, stderr = rendered.split("stdout:\n", 1)[1].split("\nstderr:\n", 1)
    marker = f"{limit - 64} bytes omitted ({limit} total)"
    assert "HEAD" in stdout
    assert "TAIL" in stdout
    assert marker in stdout
    assert "OPEN" in stderr
    assert "STOP" in stderr
    assert marker in stderr


@pytest.mark.parametrize(
    ("invalid_field", "error"),
    [
        ("kind", "unknown event kind"),
        ("status", "mutant status does not match its outcome"),
        ("complete", "mutation run did not complete successfully"),
    ],
)
def test_smoke_report_failure_diagnostics_are_bounded(
    invalid_field: str, error: str
) -> None:
    payload = "\0" * 128_000
    records = [
        json.loads(line)
        for line in mutation_jsonl_output(
            [executed_smoke_mutant({"Exit": 1}, "complete")]
        ).splitlines()
    ]
    if invalid_field == "kind":
        records[1]["kind"] = f"HEAD{payload}TAIL"
    elif invalid_field == "status":
        records[-2]["status"] = {"nested": [payload]}
    else:
        records[-1].update(complete=False, opaque=payload)

    with pytest.raises(AssertionError, match=error) as failure:
        assert_mutation_result("\n".join(map(json.dumps, records)))

    diagnostic = str(failure.value)
    assert len(diagnostic) < 50_000
    if invalid_field == "kind":
        assert "HEAD" in diagnostic
        assert "TAIL" in diagnostic
        assert "characters omitted" in diagnostic


@pytest.mark.parametrize("readback_outcome", ["usable", "unusable", "wrong_source"])
def test_exercise_cli_checks_the_report_snapshot(
    tmp_path: Path, mocker: MockerFixture, readback_outcome: str
) -> None:
    executable = tmp_path / "hoimin"
    executable.touch()
    output = mutation_jsonl_output([executed_smoke_mutant({"Exit": 1}, "complete")])
    archived = zstd.compress(output.encode("utf-8"))
    project = tmp_path / "fixture"
    report = project / "run.jsonl.zst"

    mutation_commands: list[list[str]] = []
    progress_commands: list[list[str]] = []

    def execute(
        argv: list[str], **kwargs: object
    ) -> subprocess.CompletedProcess[str] | subprocess.CompletedProcess[bytes]:
        if argv[1] == "--version":
            return subprocess.CompletedProcess(argv, 0, "hoimin 0.14.0\n", "")
        if argv[1] == "--help":
            return subprocess.CompletedProcess(argv, 0, "Usage: hoimin <COMMAND>\n", "")
        assert kwargs["text"] is False
        assert kwargs.get("output_limit") == wheel_smoke.REPORT_BYTE_LIMIT
        if argv[1] == "progress":
            progress_commands.append(argv)
            report.write_bytes(b"replacement")
            snapshot = Path(argv[2])
            assert argv[2:] == [str(snapshot), str(snapshot)]
            assert snapshot.read_bytes() == archived
            item = {"source": str(snapshot), "usable": True, "reason": None}
            second = item.copy()
            if readback_outcome == "unusable":
                second.update(usable=False, reason="baseline_failed")
            elif readback_outcome == "wrong_source":
                second.update(source=str(report))
            receipt = json.dumps({"inputs": [item, second]}).encode()
            return subprocess.CompletedProcess(argv, 0, receipt, b"")
        mutation_commands.append(argv)
        assert Path(argv[argv.index("--report-out") + 1]) == report
        report.write_bytes(archived)
        return subprocess.CompletedProcess(argv, 0, output.encode("utf-8"), b"")

    mocker.patch("wheel_smoke.run", side_effect=execute)

    if readback_outcome == "usable":
        exercise_cli(executable, Path(sys.executable), project, "0.14.0")
    else:
        with pytest.raises(AssertionError, match="smoke report readback"):
            exercise_cli(executable, Path(sys.executable), project, "0.14.0")

    assert len(mutation_commands) == 1
    assert "--format" not in mutation_commands[0]
    assert len(progress_commands) == 1
    assert not Path(progress_commands[0][2]).exists()


@pytest.mark.parametrize(
    "boundary", ["start", "finish", "incomplete", "failure", "aggregate", "empty"]
)
def test_mutation_result_rejects_invalid_jsonl_completion(boundary: str) -> None:
    events = [
        json.loads(line)
        for line in mutation_jsonl_output(
            [executed_smoke_mutant({"Exit": 1}, "complete")]
        ).splitlines()
    ]
    events = damaged_completion(events, boundary)
    output = "\n".join(json.dumps(event) for event in events)
    with pytest.raises(AssertionError):
        assert_mutation_result(output)


@pytest.mark.parametrize(
    ("version", "supported"),
    [("3.13.11", False), ("3.14.9", True), ("3.15.1", True), ("3.16.0", False)],
)
def test_distribution_supports_only_python_314_and_315(
    version: str, *, supported: bool
) -> None:
    project = tomllib.loads(
        (Path(__file__).resolve().parents[1] / "pyproject.toml").read_text(
            encoding="utf-8"
        )
    )["project"]

    assert (version in SpecifierSet(project["requires-python"])) is supported
    assert "Programming Language :: Python :: 3.15" in project["classifiers"]


def prepare_distribution_smoke(
    tmp_path: Path, mocker: MockerFixture, *, write_report: bool
) -> tuple[Path, Path, Mock, Mock]:
    wheel = tmp_path / "hoimin.whl"
    wheel.write_bytes(b"wheel contents")
    report = tmp_path / "report.json"
    if write_report:
        mocker.patch.dict(os.environ, {"HOIMIN_SMOKE_REPORT": str(report)})
    else:
        mocker.patch.dict(os.environ)
        os.environ.pop("HOIMIN_SMOKE_REPORT", None)
    mocker.patch.object(wheel_smoke, "wheel_path", return_value=wheel)
    mocker.patch.object(
        wheel_smoke, "wheel_metadata", return_value=wheel_smoke.EXPECTED_WHEEL_METADATA
    )
    mocker.patch.object(wheel_smoke.venv.EnvBuilder, "create")
    exercise = create_autospec(wheel_smoke.exercise_cli)
    mocker.patch.object(wheel_smoke, "exercise_cli", exercise)
    calls = create_autospec(
        wheel_smoke.run, return_value=subprocess.CompletedProcess([], 0, "", "")
    )
    mocker.patch.object(wheel_smoke, "run", calls)
    return wheel, report, cast("Mock", calls), cast("Mock", exercise)


def test_distribution_smoke_uses_the_running_python_without_report(
    tmp_path: Path, mocker: MockerFixture
) -> None:
    wheel, report, calls, _exercise = prepare_distribution_smoke(
        tmp_path, mocker, write_report=False
    )

    result = main()

    assert result == 0
    assert not report.exists()
    snapshot = calls.call_args_list[0].kwargs["cwd"] / wheel.name
    assert calls.call_args_list[0].args[0] == [
        "uvx",
        "--python",
        sys.executable,
        "--from",
        str(snapshot),
        "hoimin",
        "--help",
    ]


def test_distribution_smoke_report_binds_wheel_and_running_python(
    tmp_path: Path, mocker: MockerFixture
) -> None:
    wheel, report, calls, _exercise = prepare_distribution_smoke(
        tmp_path, mocker, write_report=True
    )
    original = wheel.read_bytes()
    consumed = []

    def install(argv: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
        candidate = Path(
            argv[argv.index("--from") + 1] if argv[0] == "uvx" else argv[-2]
        )
        consumed.append(candidate.read_bytes())
        if argv[0] == "uvx":
            wheel.write_bytes(b"replacement between installers")
        return subprocess.CompletedProcess(argv, 0, "", "")

    calls.side_effect = install
    result = main()
    evidence = json.loads(report.read_text(encoding="utf-8"))

    assert result == 0
    assert evidence["wheel"] == wheel.name
    assert consumed == [original, original]
    assert evidence["sha256"] == hashlib.sha256(original).hexdigest()


@pytest.mark.parametrize(
    ("os_name", "python_relative", "executable_relative"),
    [
        ("posix", "bin/python", "bin/hoimin"),
        ("nt", "Scripts/python.exe", "Scripts/hoimin.exe"),
    ],
)
def test_distribution_smoke_installs_and_exercises_platform_environment(
    tmp_path: Path,
    mocker: MockerFixture,
    os_name: str,
    python_relative: str,
    executable_relative: str,
) -> None:
    wheel, _report, calls, exercise = prepare_distribution_smoke(
        tmp_path, mocker, write_report=False
    )
    mocker.patch.object(
        wheel_smoke,
        "os",
        SimpleNamespace(
            name=os_name,
            environ=os.environ,
            open=os.open,
            fstat=os.fstat,
            O_NONBLOCK=getattr(os, "O_NONBLOCK", 0),
        ),
    )
    mocker.patch.object(
        wheel_smoke,
        "project_identity",
        create_autospec(
            wheel_smoke.project_identity, return_value=("hoimin", Version("2.3.4.dev5"))
        ),
    )

    result = main()

    assert result == 0
    assert calls.call_count == 2
    temporary_root = calls.call_args_list[0].kwargs["cwd"]
    python = temporary_root / "environment" / python_relative
    executable = temporary_root / "environment" / executable_relative
    assert calls.call_args_list[1].args[0] == [
        str(python),
        "-m",
        "pip",
        "install",
        "--disable-pip-version-check",
        str(temporary_root / wheel.name),
        "pytest>=9,<10",
    ]
    exercise.assert_called_once_with(
        executable, python, temporary_root / "project", "2.3.4.dev5"
    )


def damaged_completion(
    events: list[dict[str, object]], boundary: str
) -> list[dict[str, object]]:
    if boundary == "start":
        events.pop(0)
    elif boundary == "finish":
        events.pop()
    elif boundary == "incomplete":
        events[-1]["complete"] = False
    elif boundary == "failure":
        events[-1]["exit_code"] = 4
    elif boundary == "aggregate":
        events = [{"mutants": [events[1]]}]
    else:
        events = []
    return events
