"""Infrastructure failure must never count as detection of a model defect."""

import hashlib
import io
import json
import os
import tarfile
import urllib.request
from pathlib import Path

import pytest
from pytest_mock import MockerFixture, MockType

from tools import verify_quint
from tools.verify_quint import canonical_trace, validate_result


def test_canonical_trace_preserves_model_state(tmp_path: Path) -> None:
    # Arrange.
    path = tmp_path / "trace.json"
    path.write_text(
        json.dumps(
            {
                "#meta": {"timestamp": 99, "source": "/host/spec.qnt", "status": "ok"},
                "vars": ["amount"],
                "states": [{"amount": {"#bigint": "3"}}],
            }
        )
    )
    # Act.
    result = json.loads(canonical_trace(path))
    # Assert.
    assert result == {
        "#meta": {"format": "ITF", "status": "ok"},
        "vars": ["amount"],
        "states": [{"amount": {"#bigint": "3"}}],
    }


@pytest.mark.parametrize("code", [0, 2, 124, 125, 126, -9])
def test_negative_control_rejects_non_violation_exit(code: int) -> None:
    # Arrange.
    output = "[violation] found a counterexample"
    # Act / Assert.
    with pytest.raises(RuntimeError, match="counterexample"):
        validate_result(code, output, counterexample=True)


@pytest.mark.parametrize("output", ["", "[failure] TLC error", "java not found"])
def test_negative_control_rejects_infrastructure_failure(output: str) -> None:
    # Arrange.
    code = 1
    # Act / Assert.
    with pytest.raises(RuntimeError, match="counterexample"):
        validate_result(code, output, counterexample=True)


def test_only_a_negative_control_accepts_an_actual_violation() -> None:
    output = "[violation] found a counterexample"
    validate_result(1, output, counterexample=True)
    with pytest.raises(RuntimeError, match="verification"):
        validate_result(1, output, counterexample=False)


@pytest.mark.parametrize(
    "main", ["GitHubReleasePublication", "PyPIPublication", "ReleaseTagReservation"]
)
def test_release_tlc_search_allows_for_tool_startup(main: str) -> None:
    model = next(m for m in verify_quint.MODELS if m.main == main)

    assert model.verification_timeout_seconds == 45
    assert verify_quint.DEFAULT_TIMEOUT_SECONDS == 20


def test_smoke_report_limits_both_jvms(tmp_path: Path, mocker: MockerFixture) -> None:
    model = next(m for m in verify_quint.MODELS if m.main == "SmokeReportWire")
    run = mocker.patch("tools.verify_quint.subprocess.run", autospec=True)
    run.return_value.stdout = run.return_value.stderr = ""
    run.return_value.returncode = 0

    verify_quint.guarded(
        ["verify"], tmp_path, model.main, apalache_heap_mib=model.apalache_heap_mib
    )

    assert run.call_args.kwargs["env"]["JVM_ARGS"] == "-Xmx512m"
    config = json.loads((verify_quint.FORMAL / model.tlc_config).read_text())
    assert config["maxHeap"] == "-Xmx512m"


@pytest.mark.parametrize(
    ("mutant", "index", "main"),
    [(None, 1, "DiskLifecycle"), ("DiskBadDelivery", 2, "DiskBadDelivery")],
)
def test_tlc_uses_model_step_and_timeout(
    tmp_path: Path,
    mocker: MockerFixture,
    mutant: str | None,
    index: int,
    main: str,
) -> None:
    # Arrange.
    def tool(
        arguments: list[str],
        _directory: Path,
        _name: str,
        *,
        timeout_seconds: int = 20,
        apalache_heap_mib: int | None = None,
    ) -> tuple[int, str]:
        assert timeout_seconds == (45 if arguments[0] == "verify" else 20)
        assert apalache_heap_mib is None
        if "--main=DiskBadDelivery" in arguments:
            return 1, "[violation] found a counterexample"
        return 0, "[ok]"

    guarded = mocker.create_autospec(verify_quint.guarded, side_effect=tool)
    mocker.patch.object(verify_quint, "guarded", guarded)
    mocker.patch.object(
        verify_quint,
        "simulate_model",
        mocker.create_autospec(verify_quint.simulate_model, return_value=None),
    )
    model = verify_quint.Model(
        "disk.qnt",
        "DiskLifecycle",
        "disk",
        mutant,
        verification_step="verifyStep",
        verification_timeout_seconds=45,
    )
    # Act.
    verify_quint.verify_model(model, tmp_path, update=False, simulate_only=False)
    # Assert.
    assert guarded.call_args_list[index].args[0] == [
        "verify",
        str(verify_quint.FORMAL / "disk.qnt"),
        "--backend=tlc",
        "--apalache-version=0.62.4",
        f"--tlc-config={verify_quint.FORMAL / 'tlc.json'}",
        f"--main={main}",
        "--step=verifyStep",
        "--invariant=Safety",
        "--verbosity=3",
    ]


@pytest.mark.parametrize("code", [1, 124, 125, 126])
def test_positive_model_rejects_failed_check(code: int) -> None:
    # Arrange.
    output = "[ok] No violation found"
    # Act / Assert.
    with pytest.raises(RuntimeError, match="verification"):
        validate_result(code, output, counterexample=False)


@pytest.fixture
def model_tools(tmp_path: Path, mocker: MockerFixture) -> tuple[Path, dict[str, int]]:

    formal = tmp_path / "formal"
    formal.mkdir()
    executable = formal / "quint"
    executable.touch()
    quint_home = tmp_path / "quint-home"
    apalache_bin = quint_home / "apalache-dist-0.62.4/apalache/bin"
    apalache_bin.mkdir(parents=True)
    (apalache_bin / "apalache-mc").touch()
    (apalache_bin / "apalache-mc.bat").touch()
    mocker.patch.dict(os.environ, {"QUINT_HOME": str(quint_home)})
    mocker.patch.multiple(
        verify_quint,
        FORMAL=formal,
        QUINT=executable,
        MODELS=(
            verify_quint.Model(
                "first.qnt",
                "First",
                "first",
                "FirstMutant",
                verification_main="FirstSeconds",
                tlc_config="tlc-512m.json",
                apalache_heap_mib=512,
            ),
            verify_quint.Model(
                "second.qnt",
                "Second",
                "second",
                scenarios=("targetStep",),
                sample_steps=25,
            ),
        ),
    )
    controls = {"negative_exit": 1, "forbid_tlc": 0}

    def tool(
        arguments: list[str],
        directory: Path,
        name: str,
        *,
        timeout_seconds: int = 20,
        apalache_heap_mib: int | None = None,
    ) -> tuple[int, str]:
        del directory, name
        assert timeout_seconds == 20
        if arguments[0] == "verify":
            if controls["forbid_tlc"]:
                pytest.fail("simulate-only launched TLC")
            if arguments[1] == str(formal / "first.qnt"):
                assert f"--tlc-config={formal / 'tlc-512m.json'}" in arguments
                assert apalache_heap_mib == 512
            if "--main=FirstMutant" in arguments:
                return controls["negative_exit"], "[violation] found a counterexample"
            if arguments[1] == str(formal / "first.qnt"):
                assert "--main=FirstSeconds" in arguments
        if arguments[0] == "run":
            pattern = next(
                arg.removeprefix("--out-itf=")
                for arg in arguments
                if arg.startswith("--out-itf=")
            )
            component = next(
                arg.removeprefix("--main=")
                for arg in arguments
                if arg.startswith("--main=")
            )
            step = next(
                arg.removeprefix("--step=")
                for arg in arguments
                if arg.startswith("--step=")
            )
            if component == "Second":
                expected = 25 if step == "step" else 12
                assert f"--max-steps={expected}" in arguments
            else:
                assert "--max-steps=24" in arguments
            for index in range(4):
                Path(pattern.replace("{seq}", str(index))).write_text(
                    json.dumps(
                        {
                            "#meta": {"status": "ok", "timestamp": 123},
                            "states": [
                                {
                                    "component": component,
                                    "step": step,
                                    "amount": {"#bigint": "7"},
                                }
                            ],
                        }
                    )
                )
        return 0, ""

    guarded = mocker.create_autospec(verify_quint.guarded, side_effect=tool)
    mocker.patch.object(verify_quint, "guarded", guarded)
    return formal, controls


def test_checked_in_replay_indexes_match_registered_models() -> None:
    traces = verify_quint.FORMAL / "traces"
    indexes = [p for p in traces.glob("*.json") if not p.name.endswith(".itf.json")]
    models = [m for m in verify_quint.MODELS if m.replay_index]
    assert sorted(p.stem for p in indexes) == sorted(m.prefix for m in models)
    for model in models:
        index = json.loads((traces / f"{model.prefix}.json").read_text())
        assert index["samples"]["maxSteps"] == model.sample_steps, model.prefix
        assert index["scenarios"]["maxSteps"] == model.scenario_steps, model.prefix
        assert index["scenarios"]["traces"] == sorted(
            f"{model.prefix}_{step}_0.itf.json" for step in model.scenarios
        )


@pytest.fixture
def indexed_model(
    model_tools: tuple[Path, dict[str, int]],
) -> tuple[Path, verify_quint.Model]:
    formal, _ = model_tools
    model = verify_quint.Model(
        "second.qnt",
        "Second",
        "second",
        scenarios=("lostCreateStep", "lostResetStep"),
        sample_steps=25,
        replay_index=True,
    )
    verify_quint.verify_model(model, formal, update=True, simulate_only=True)
    return formal, model


def test_index_separates_scheduled_and_sampled_traces(
    indexed_model: tuple[Path, verify_quint.Model],
) -> None:
    formal, model = indexed_model
    traces = formal / "traces"
    index = json.loads((traces / f"{model.prefix}.json").read_text())
    assert index["samples"]["maxSteps"] == model.sample_steps
    assert index["scenarios"]["maxSteps"] == model.scenario_steps
    assert index["scenarios"]["traces"] == [
        f"{model.prefix}_{step}_0.itf.json" for step in model.scenarios
    ]
    assert sorted(index["samples"]["traces"] + index["scenarios"]["traces"]) == sorted(
        p.name for p in traces.glob("*.itf.json")
    )
    verify_quint.verify_model(model, formal, update=False, simulate_only=True)


@pytest.mark.parametrize("group", ["samples", "scenarios"])
@pytest.mark.parametrize("stale", ["traces", "maxSteps"])
def test_rejects_stale_replay_index(
    indexed_model: tuple[Path, verify_quint.Model], group: str, stale: str
) -> None:
    formal, model = indexed_model
    path = formal / "traces" / f"{model.prefix}.json"
    index = json.loads(path.read_text())
    if stale == "traces":
        index[group]["traces"][-1] = index[group]["traces"][0]
    else:
        index[group]["maxSteps"] -= 1
    path.write_text(json.dumps(index, indent=2) + "\n")
    with pytest.raises(RuntimeError, match="Stale replay index"):
        verify_quint.verify_model(model, formal, update=False, simulate_only=True)


@pytest.mark.parametrize(
    "change", ["missing", "renamed", "replaced", "extra", "backup"]
)
def test_rejects_incorrect_indexed_files(
    indexed_model: tuple[Path, verify_quint.Model], change: str
) -> None:
    formal, model = indexed_model
    traces = formal / "traces"
    required = traces / f"{model.prefix}_lostCreateStep_0.itf.json"
    other = traces / f"{model.prefix}_unknownStep_0.itf.json"
    if change == "missing":
        required.unlink()
    elif change == "renamed":
        required.rename(other)
    elif change == "replaced":
        replacement = traces / f"{model.prefix}_lostResetStep_0.itf.json"
        required.write_bytes(replacement.read_bytes())
    elif change == "backup":
        required.with_suffix(".bak").write_bytes(required.read_bytes())
    else:
        other.write_bytes(required.read_bytes())
    with pytest.raises(
        RuntimeError, match=r"Stale Quint oracle|Unexpected replay files"
    ):
        verify_quint.verify_model(model, formal, update=False, simulate_only=True)


@pytest.fixture
def cold_apalache_download(
    model_tools: tuple[Path, dict[str, int]], mocker: MockerFixture
) -> tuple[Path, MockType]:
    formal, _ = model_tools
    quint_home = formal.parent / "cold-quint-home"
    mocker.patch.dict(os.environ, {"QUINT_HOME": str(quint_home)})
    archive_bytes = io.BytesIO()
    payload = b"Apalache launcher"
    with tarfile.open(fileobj=archive_bytes, mode="w:gz") as archive:
        for name in ("apalache-mc", "apalache-mc.bat"):
            launcher = tarfile.TarInfo(f"apalache/bin/{name}")
            launcher.size = len(payload)
            launcher.mode = 0o755
            archive.addfile(launcher, io.BytesIO(payload))
    contents = archive_bytes.getvalue()
    mocker.patch.object(
        verify_quint, "APALACHE_SHA256", hashlib.sha256(contents).hexdigest()
    )
    download = mocker.create_autospec(
        urllib.request.urlopen, return_value=io.BytesIO(contents)
    )
    mocker.patch.object(urllib.request, "urlopen", download)
    return quint_home / "apalache-dist-0.62.4/apalache", download


def test_cold_tlc_installs_apalache_with_matching_digest(
    cold_apalache_download: tuple[Path, MockType],
) -> None:
    installed, download = cold_apalache_download

    verify_quint.verify(update=True)

    assert (installed / "bin/apalache-mc").read_bytes() == b"Apalache launcher"
    download.assert_called_once()
    assert download.call_args.args == (
        "https://github.com/apalache-mc/apalache/releases/download/v0.62.4/apalache.tgz",
    )
    assert download.call_args.kwargs["timeout"] > 0


def test_cold_tlc_rejects_apalache_with_mismatched_digest(
    cold_apalache_download: tuple[Path, MockType], mocker: MockerFixture
) -> None:
    installed, download = cold_apalache_download
    mocker.patch.object(verify_quint, "APALACHE_SHA256", "0" * 64)

    with pytest.raises(RuntimeError, match="SHA-256"):
        verify_quint.verify(update=True)

    download.assert_called_once()
    assert not installed.exists()


@pytest.mark.usefixtures("model_tools")
def test_tlc_reuses_cached_apalache(mocker: MockerFixture) -> None:
    download = mocker.create_autospec(
        urllib.request.urlopen,
        side_effect=AssertionError("unexpected Apalache download"),
    )
    mocker.patch.object(urllib.request, "urlopen", download)

    verify_quint.verify(update=True)

    download.assert_not_called()


@pytest.mark.parametrize(
    ("prefix", "component"), [("first", "First"), ("second", "Second")]
)
def test_publishes_each_registered_model(
    model_tools: tuple[Path, dict[str, int]], prefix: str, component: str
) -> None:
    # Arrange.

    formal, _ = model_tools
    # Act.
    verify_quint.verify(update=True)
    # Assert.
    trace = json.loads((formal / f"traces/{prefix}_3.itf.json").read_text())
    assert trace["states"] == [
        {"component": component, "step": "step", "amount": {"#bigint": "7"}}
    ]


def test_rejects_stale_oracle_in_later_model(
    model_tools: tuple[Path, dict[str, int]],
) -> None:
    # Arrange.

    formal, _ = model_tools
    verify_quint.verify(update=True)
    (formal / "traces/second_0.itf.json").write_text("{}")
    # Act / Assert.
    with pytest.raises(RuntimeError, match=r"Stale Quint oracle.*second_0"):
        verify_quint.verify(update=False)


@pytest.mark.parametrize(
    ("index", "prefix"), [(1, "first"), (2, "second")], ids=["first", "second"]
)
def test_shard_publishes_only_its_models(
    model_tools: tuple[Path, dict[str, int]], index: int, prefix: str
) -> None:
    formal, _ = model_tools

    verify_quint.verify(update=True, shard=(index, 2))

    traces = list((formal / "traces").glob("*.itf.json"))
    assert traces
    assert all(path.name.startswith(prefix + "_") for path in traces)


@pytest.mark.parametrize(
    ("index", "unselected"), [(1, "second"), (2, "first")], ids=["first", "second"]
)
def test_shard_ignores_stale_oracle_from_unselected_model(
    model_tools: tuple[Path, dict[str, int]], index: int, unselected: str
) -> None:
    formal, _ = model_tools
    verify_quint.verify(update=True)
    (formal / f"traces/{unselected}_0.itf.json").write_text("{}")

    verify_quint.verify(update=False, shard=(index, 2))


@pytest.mark.usefixtures("model_tools")
@pytest.mark.parametrize("shard", [(0, 2), (3, 2), (1, 0), (1, 3)])
def test_invalid_shard_cannot_select_an_empty_registry(shard: tuple[int, int]) -> None:
    with pytest.raises(ValueError, match="shard"):
        verify_quint.verify(update=False, shard=shard)


@pytest.mark.parametrize("exit_code", [0, 2, 124, 125, 126])
def test_negative_tool_failure_stops_model_pipeline(
    model_tools: tuple[Path, dict[str, int]], exit_code: int
) -> None:
    # Arrange.

    _, controls = model_tools
    controls["negative_exit"] = exit_code
    # Act / Assert.
    with pytest.raises(RuntimeError, match="counterexample"):
        verify_quint.verify(update=True)


def test_simulate_only_publishes_without_tlc(
    model_tools: tuple[Path, dict[str, int]],
    tmp_path: Path,
    mocker: MockerFixture,
) -> None:
    # Arrange.

    formal, controls = model_tools
    controls["forbid_tlc"] = 1
    quint_home = tmp_path / "cold-quint-home"
    mocker.patch.dict(os.environ, {"QUINT_HOME": str(quint_home)})
    # Act.
    verify_quint.verify(update=True, simulate_only=True)
    # Assert.
    assert (formal / "traces/second_3.itf.json").is_file()
    assert not quint_home.exists()


def test_simulation_only_model_publishes_without_tlc(
    model_tools: tuple[Path, dict[str, int]],
) -> None:
    # Arrange.
    formal, controls = model_tools
    controls["forbid_tlc"] = 1
    build = formal / "_build"
    build.mkdir()
    model = verify_quint.Model("first.qnt", "First", "first", simulation_only=True)
    # Act.
    verify_quint.verify_model(model, build, update=True, simulate_only=False)
    # Assert.
    assert (formal / "traces/first_3.itf.json").is_file()


@pytest.fixture
def simulation_mutant(
    mocker: MockerFixture,
) -> tuple[verify_quint.Model, MockType]:
    guarded = mocker.create_autospec(verify_quint.guarded)
    mocker.patch.object(verify_quint, "guarded", guarded)
    mocker.patch.object(
        verify_quint,
        "simulate_model",
        mocker.create_autospec(verify_quint.simulate_model, return_value=None),
    )
    model = verify_quint.Model(
        "first.qnt",
        "First",
        "first",
        simulation_only=True,
        simulation_mutant_step="brokenStep",
    )
    return model, guarded


def assert_simulation_mutant_was_checked(guarded: MockType) -> None:
    calls = [call.args[0] for call in guarded.call_args_list]
    assert [call[0] for call in calls] == ["typecheck", "run"]
    assert "--step=brokenStep" in calls[1]
    assert "--invariant=Safety" in calls[1]


def test_model_accepts_a_semantic_simulation_violation(
    simulation_mutant: tuple[verify_quint.Model, MockType], tmp_path: Path
) -> None:
    model, guarded = simulation_mutant
    guarded.side_effect = [
        (0, ""),
        (1, "[violation] Found an issue\nerror: Invariant violated"),
    ]

    verify_quint.verify_model(model, tmp_path, update=False, simulate_only=True)

    assert_simulation_mutant_was_checked(guarded)


def test_saved_counterexample_requires_fresh_violation_trace(
    mocker: MockerFixture, tmp_path: Path
) -> None:
    mocker.patch.object(verify_quint, "FORMAL", tmp_path)
    build = tmp_path / "_build"
    build.mkdir()
    model = verify_quint.Model("first.qnt", "First", "first", save_counterexample=True)
    violation = (1, "[violation] Found an issue\nerror: Invariant violated")

    def simulate(arguments: list[str], _directory: Path, _name: str) -> tuple[int, str]:
        path = next(a.split("=", 1)[1] for a in arguments if a.startswith("--out-itf="))
        Path(path).write_text(
            json.dumps({"#meta": {"status": "violation"}, "states": [{"n": 1}]})
        )
        return violation

    guarded = mocker.patch.object(verify_quint, "guarded", side_effect=simulate)
    verify_quint.check_simulation_mutant(model, build, "first.qnt", "bad", update=True)
    saved = tmp_path / "counterexamples/first_bad.itf.json"
    assert json.loads(saved.read_text())["states"] == [{"n": 1}]
    verify_quint.check_simulation_mutant(model, build, "first.qnt", "bad", update=False)
    saved.write_text("{}")
    with pytest.raises(RuntimeError, match="Stale Quint oracle"):
        verify_quint.check_simulation_mutant(
            model, build, "first.qnt", "bad", update=False
        )
    guarded.side_effect = None
    guarded.return_value = violation
    with pytest.raises(FileNotFoundError):
        verify_quint.check_simulation_mutant(
            model, build, "first.qnt", "bad", update=True
        )


@pytest.mark.parametrize(
    ("code", "output"),
    [
        pytest.param(
            1,
            "[violation] Found an issue\nerror: unsupported expression",
            id="unsupported-expression",
        ),
        pytest.param(1, "error: Invariant violated", id="missing-violation-marker"),
        pytest.param(0, "[ok] No violation found", id="no-violation"),
        pytest.param(
            125,
            "[violation] Found an issue\nerror: Invariant violated",
            id="resource-limit",
        ),
    ],
)
def test_model_rejects_simulation_without_a_semantic_violation(
    simulation_mutant: tuple[verify_quint.Model, MockType],
    tmp_path: Path,
    code: int,
    output: str,
) -> None:
    model, guarded = simulation_mutant
    guarded.side_effect = [(0, ""), (code, output)]

    with pytest.raises(RuntimeError, match="semantic simulation violation"):
        verify_quint.verify_model(model, tmp_path, update=False, simulate_only=True)

    assert_simulation_mutant_was_checked(guarded)


def test_publishes_targeted_model_schedule(
    model_tools: tuple[Path, dict[str, int]],
) -> None:
    # Arrange.
    formal, _ = model_tools
    # Act.
    verify_quint.verify(update=True)
    # Assert.
    trace = json.loads((formal / "traces/second_targetStep_0.itf.json").read_text())
    assert trace["states"][0]["component"] == "Second"


def test_rejects_stale_targeted_schedule(
    model_tools: tuple[Path, dict[str, int]],
) -> None:
    # Arrange.
    formal, _ = model_tools
    verify_quint.verify(update=True)
    (formal / "traces/second_targetStep_0.itf.json").write_text("{}")
    # Act / Assert.
    with pytest.raises(RuntimeError, match=r"Stale Quint oracle.*second_targetStep_0"):
        verify_quint.verify(update=False)
