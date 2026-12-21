"""Release SBOM behavioral contracts."""

import hashlib
import json
import subprocess
import sys
from collections.abc import Callable
from operator import setitem
from pathlib import Path
from typing import Any, cast
from unittest.mock import Mock, call, create_autospec

import pytest
import yaml
from pytest_mock import MockerFixture
from sbom_fixtures import COMMIT, capture_file, raw_bom, source_tree
from test_release import release_assets

from tools import capture_sbom, release, sbom


@pytest.fixture
def utf8_child(mocker: MockerFixture) -> str:
    # Model Windows' default codec while executing a real child process.
    original_text_encoding_spec = getattr(subprocess, "_text_encoding")  # noqa: B009 -- CPython encoding boundary.
    mocker.patch.object(
        subprocess,
        "_text_encoding",
        create_autospec(original_text_encoding_spec, side_effect=lambda: "cp1252"),
    )
    return (
        "import sys; "
        "sys.stdout.buffer.write('裏側\\n'.encode('utf-8')); "
        "sys.stderr.buffer.write('診断\\n'.encode('utf-8')); "
    )


def test_capture_decodes_successful_tool_output_as_utf8(
    tmp_path: Path, utf8_child: str
) -> None:
    result = capture_sbom.run(
        tmp_path, sys.executable, "-c", utf8_child + "sys.exit(0)"
    )

    assert result == "裏側"


def test_capture_decodes_failed_tool_output_as_utf8(
    tmp_path: Path, utf8_child: str
) -> None:
    with pytest.raises(subprocess.CalledProcessError) as error:
        capture_sbom.run(tmp_path, sys.executable, "-c", utf8_child + "sys.exit(7)")

    assert error.value.returncode == 7
    assert error.value.stdout == "裏側\n"
    assert error.value.stderr == "診断\n"


def test_release_without_sboms_is_rejected(tmp_path: Path) -> None:
    release_assets(tmp_path)

    with pytest.raises(ValueError, match="missing"):
        release.checksums(tmp_path, "1.2.3")

    assert not (tmp_path / "SHA256SUMS").exists()


def test_sbom_preserves_transitive_graph_and_binds_artifact(tmp_path: Path) -> None:
    source_tree(tmp_path)
    asset = tmp_path / "hoimin-v1.2.3-linux-x86_64.tar.gz"
    asset.write_bytes(b"archive")
    raw = capture_file(tmp_path, "x86_64-unknown-linux-gnu")

    path = sbom.finalize(
        tmp_path, raw, asset, "linux-x86_64", "standalone", "1.2.3", COMMIT
    )
    data = json.loads(path.read_text())

    sbom.validate(path, asset, "linux-x86_64", "standalone", "1.2.3", COMMIT)

    props = {p["name"]: p["value"] for p in data["metadata"]["properties"]}

    parser = next(c for c in data["components"] if c["name"] == "ruff_python_parser")

    assert path.name == "hoimin-v1.2.3-linux-x86_64-standalone.cdx.json"
    assert props["hoimin:artifact:sha256"] == hashlib.sha256(b"archive").hexdigest()
    assert props["hoimin:commit"] == COMMIT
    assert {c["name"] for c in data["components"]} == {
        "hoimin-budget-math",
        "hoimin-core",
        "hoimin-python",
        "ruff_python_parser",
        "stacker",
    }
    assert parser["pedigree"]["notes"]
    assert COMMIT in parser["purl"]


@pytest.mark.parametrize(
    "corrupt",
    [
        pytest.param(
            lambda data: setitem(data["metadata"]["component"], "version", "9.9.9"),
            id="version",
        ),
        pytest.param(
            lambda data: setitem(
                next(
                    p
                    for p in data["metadata"]["properties"]
                    if p["name"] == "hoimin:commit"
                ),
                "value",
                "wrong",
            ),
            id="commit",
        ),
        pytest.param(
            lambda data: setitem(
                next(
                    p
                    for p in data["metadata"]["properties"]
                    if p["name"] == "cdx:rustc:sbom:target:triple"
                ),
                "value",
                "wrong",
            ),
            id="target",
        ),
        pytest.param(
            lambda data: setitem(
                next(
                    p
                    for p in data["metadata"]["properties"]
                    if p["name"] == "hoimin:artifact:sha256"
                ),
                "value",
                "wrong",
            ),
            id="artifact",
        ),
        pytest.param(
            lambda data: setitem(
                next(
                    p
                    for p in data["metadata"]["properties"]
                    if p["name"] == "hoimin:lock:sha256"
                ),
                "value",
                "wrong",
            ),
            id="lock",
        ),
        pytest.param(lambda data: setitem(data, "bomFormat", "other"), id="schema"),
        pytest.param(lambda data: setitem(data, "components", []), id="empty"),
        pytest.param(
            lambda data: data["components"].append(data["components"][0]),
            id="duplicate",
        ),
        pytest.param(
            lambda data: data["dependencies"][0]["dependsOn"].append("missing"),
            id="edge",
        ),
        pytest.param(lambda data: data["dependencies"].pop(), id="node"),
        pytest.param(
            lambda data: data["dependencies"][3].pop("dependsOn"),
            id="missing-leaf-edges-after-capture",
        ),
        pytest.param(
            lambda data: setitem(data["dependencies"][2], "dependsOn", []), id="orphan"
        ),
        pytest.param(
            lambda data: setitem(data["components"][1], "properties", []),
            id="provenance",
        ),
        pytest.param(
            lambda data: setitem(data["components"][1], "name", "other"), id="parser"
        ),
        pytest.param(
            lambda data: setitem(data["metadata"]["tools"][0], "version", "0.0.0"),
            id="generator",
        ),
        pytest.param(
            lambda data: setitem(
                data["metadata"]["component"], "components", [data["components"][0]]
            ),
            id="nested-duplicate",
        ),
        pytest.param(
            lambda data: setitem(
                data["components"][1],
                "properties",
                [
                    p
                    for p in data["components"][1]["properties"]
                    if p["name"] != "hoimin:vendor:readme-sha256"
                ],
            ),
            id="readme",
        ),
        pytest.param(
            lambda data: setitem(
                data["components"][1],
                "externalReferences",
                [{"type": "documentation", "url": "https://example.com/wrong-commit"}],
            ),
            id="readme-url",
        ),
        pytest.param(
            lambda data: setitem(data["metadata"], "tools", {"components": []}),
            id="tools-object",
        ),
    ],
)
def test_corrupt_sbom_is_rejected(
    tmp_path: Path, corrupt: Callable[[dict[str, Any]], object]
) -> None:
    source_tree(tmp_path)
    asset = tmp_path / "archive.tar.gz"
    asset.write_bytes(b"archive")

    path = sbom.finalize(
        tmp_path,
        capture_file(tmp_path, "x86_64-unknown-linux-gnu"),
        asset,
        "linux-x86_64",
        "standalone",
        "1.2.3",
        COMMIT,
    )
    data = json.loads(path.read_text())
    corrupt(data)
    path.write_text(json.dumps(data))

    with pytest.raises(ValueError, match=r".+"):
        sbom.validate(path, asset, "linux-x86_64", "standalone", "1.2.3", COMMIT)


@pytest.fixture
def cargo_capture(mocker: MockerFixture) -> Callable[[bytes], Mock]:
    original_run_spec = capture_sbom.run

    def install(lock_contents: bytes) -> Mock:
        def cyclonedx(root: Path, *_args: str) -> str:
            path = root / "crates/hoimin-cli/hoimin-release-sbom.json"
            path.parent.mkdir(parents=True, exist_ok=True)
            bom = raw_bom()
            for row in bom["dependencies"]:
                if not row["dependsOn"]:
                    del row["dependsOn"]
            path.write_text(json.dumps(bom))
            for member in ("hoimin-budget-math", "hoimin-core", "hoimin-python"):
                sidecar = root / "crates" / member / "hoimin-release-sbom.json"
                sidecar.parent.mkdir(parents=True, exist_ok=True)
                sidecar.write_text("generated sidecar")
            (root / "Cargo.lock").write_bytes(lock_contents)
            return "rustc fixture"

        def command(root: Path, *args: str) -> str:
            handlers = {
                ("cargo", "cyclonedx", "--version"): lambda *_args: (
                    "cargo-cyclonedx-cyclonedx 0.5.10"
                ),
                (
                    "cargo",
                    "metadata",
                    "--locked",
                    "--format-version",
                    "1",
                    "--no-default-features",
                    "--filter-platform",
                    "x86_64-unknown-linux-gnu",
                ): lambda *_args: "metadata fixture",
                (
                    "cargo",
                    "cyclonedx",
                    "--manifest-path",
                    "crates/hoimin-cli/Cargo.toml",
                    "--format",
                    "json",
                    "--spec-version",
                    "1.5",
                    "--no-default-features",
                    "--target",
                    "x86_64-unknown-linux-gnu",
                    "--override-filename",
                    "hoimin-release-sbom",
                ): cyclonedx,
                ("rustc", "-vV"): lambda *_args: "rustc fixture",
            }
            return handlers[args](root, *args)

        runner = create_autospec(original_run_spec, side_effect=command)
        mocker.patch.object(capture_sbom, "run", runner)
        return cast("Mock", runner)

    return install


def test_capture_matches_real_generator_version_and_preserves_lock(
    tmp_path: Path, cargo_capture: Callable[[bytes], Mock]
) -> None:
    source_tree(tmp_path)
    before = (tmp_path / "Cargo.lock").read_bytes()
    runner = cargo_capture(before)
    output = tmp_path / "result.json"

    capture_sbom.capture(tmp_path, "x86_64-unknown-linux-gnu", output)

    bom = json.loads(output.read_text())["bom"]
    assert bom["components"][2]["name"] == "stacker"
    assert bom["dependencies"] == raw_bom()["dependencies"]
    assert (tmp_path / "Cargo.lock").read_bytes() == before
    workspace = runner.call_args_list[0].args[0]
    assert workspace != tmp_path.resolve()
    assert not workspace.exists()
    assert runner.call_args_list == [
        call(workspace, "cargo", "cyclonedx", "--version"),
        call(
            workspace,
            "cargo",
            "metadata",
            "--locked",
            "--format-version",
            "1",
            "--no-default-features",
            "--filter-platform",
            "x86_64-unknown-linux-gnu",
        ),
        call(
            workspace,
            "cargo",
            "cyclonedx",
            "--manifest-path",
            "crates/hoimin-cli/Cargo.toml",
            "--format",
            "json",
            "--spec-version",
            "1.5",
            "--no-default-features",
            "--target",
            "x86_64-unknown-linux-gnu",
            "--override-filename",
            "hoimin-release-sbom",
        ),
        call(workspace, "rustc", "-vV"),
    ]
    assert json.loads(output.read_text())["rustc"] == "rustc fixture"


def test_capture_rejects_changed_private_lock(
    tmp_path: Path, cargo_capture: Callable[[bytes], Mock]
) -> None:
    source_tree(tmp_path)
    before = (tmp_path / "Cargo.lock").read_bytes()
    cargo_capture(b"changed")
    output = tmp_path / "result.json"

    with pytest.raises(ValueError, match=r"changed the isolated Cargo\.lock"):
        capture_sbom.capture(tmp_path, "x86_64-unknown-linux-gnu", output)

    assert not output.exists()
    assert (tmp_path / "Cargo.lock").read_bytes() == before


def test_successful_capture_removes_workspace_sidecars(
    tmp_path: Path, cargo_capture: Callable[[bytes], Mock]
) -> None:
    source_tree(tmp_path)
    before = (tmp_path / "Cargo.lock").read_bytes()
    cargo_capture(before)
    output = tmp_path / "result.json"

    capture_sbom.capture(tmp_path, "x86_64-unknown-linux-gnu", output)

    assert not list(tmp_path.glob("crates/*/hoimin-release-sbom.json"))


def test_failed_capture_removes_workspace_sidecars(
    tmp_path: Path, cargo_capture: Callable[[bytes], Mock]
) -> None:
    source_tree(tmp_path)
    cargo_capture(b"changed")
    output = tmp_path / "result.json"

    with pytest.raises(ValueError, match=r"changed the isolated Cargo\.lock"):
        capture_sbom.capture(tmp_path, "x86_64-unknown-linux-gnu", output)

    assert not list(tmp_path.glob("crates/*/hoimin-release-sbom.json"))


@pytest.mark.parametrize("corruption", ["missing", "duplicate", "version"])
def test_python_repository_component_requires_one_matching_version(
    tmp_path: Path, corruption: str
) -> None:
    source_tree(tmp_path)
    asset = tmp_path / "archive.tar.gz"
    asset.write_bytes(b"archive")

    path = sbom.finalize(
        tmp_path,
        capture_file(tmp_path, "x86_64-unknown-linux-gnu"),
        asset,
        "linux-x86_64",
        "standalone",
        "1.2.3",
        COMMIT,
    )
    data = json.loads(path.read_text())
    component = next(c for c in data["components"] if c["name"] == "hoimin-python")
    damage_python_component(data, component, corruption)
    path.write_text(json.dumps(data))

    with pytest.raises(ValueError, match="wrong hoimin-python version"):
        sbom.validate(path, asset, "linux-x86_64", "standalone", "1.2.3", COMMIT)


@pytest.mark.parametrize("corruption", ["missing", "version"])
def test_budget_math_identity_is_required(tmp_path: Path, corruption: str) -> None:
    source_tree(tmp_path)
    asset = tmp_path / "hoimin-v1.2.3-linux-x86_64.tar.gz"
    asset.write_bytes(b"archive")

    path = sbom.finalize(
        tmp_path,
        capture_file(tmp_path, "x86_64-unknown-linux-gnu"),
        asset,
        "linux-x86_64",
        "standalone",
        "1.2.3",
        COMMIT,
    )
    data = json.loads(path.read_text())
    component = next(c for c in data["components"] if c["name"] == "hoimin-budget-math")
    damage_budget_math_component(data, component, corruption)
    path.write_text(json.dumps(data))

    with pytest.raises(ValueError, match="wrong hoimin-budget-math version"):
        sbom.validate(path, asset, "linux-x86_64", "standalone", "1.2.3", COMMIT)


@pytest.mark.parametrize(
    "crate_name",
    [
        "ruff_python_ast",
        "ruff_python_trivia",
        "ruff_source_file",
        "ruff_text_size",
        "ruff_unicode_names2",
        "ruff_unicode_names2_generator",
        "ruff_cache",
        "ruff_macros",
    ],
)
def test_sbom_preserves_registry_ruff_identity(tmp_path: Path, crate_name: str) -> None:
    source_tree(tmp_path)
    asset = tmp_path / "hoimin-v1.2.3-linux-x86_64.tar.gz"
    asset.write_bytes(b"archive")
    raw = capture_file(tmp_path, "x86_64-unknown-linux-gnu")
    capture = json.loads(raw.read_text())
    capture["bom"]["components"].append(
        {
            "type": "library",
            "name": crate_name,
            "version": "0.0.25",
            "bom-ref": "ast",
            "purl": f"pkg:cargo/{crate_name}@0.0.25",
            "properties": [{"name": "captured:source", "value": "crates.io"}],
        }
    )
    capture["bom"]["dependencies"].append({"ref": "ast", "dependsOn": []})
    next(d for d in capture["bom"]["dependencies"] if d["ref"] == "ruff_python_parser")[
        "dependsOn"
    ].append("ast")
    expected = capture["bom"]["components"][-1].copy()
    raw.write_text(json.dumps(capture))

    path = sbom.finalize(
        tmp_path, raw, asset, "linux-x86_64", "standalone", "1.2.3", COMMIT
    )
    data = json.loads(path.read_text())
    component = next(c for c in data["components"] if c["name"] == crate_name)

    assert component == expected


def damage_python_component(
    data: dict[str, Any], component: dict[str, Any], corruption: str
) -> None:
    if corruption == "missing":
        data["components"].remove(component)
        data["dependencies"] = [
            node for node in data["dependencies"] if node["ref"] != "hoimin-python"
        ]
        data["dependencies"][0]["dependsOn"].remove("hoimin-python")
        data["dependencies"][0]["dependsOn"].append("ruff_python_parser")
    elif corruption == "duplicate":
        data["components"].append({**component, "bom-ref": "python-duplicate"})
        data["dependencies"].append({"ref": "python-duplicate", "dependsOn": []})
        data["dependencies"][0]["dependsOn"].append("python-duplicate")
    else:
        component["version"] = "9.9.9"


def damage_budget_math_component(
    data: dict[str, Any], component: dict[str, Any], corruption: str
) -> None:
    if corruption == "missing":
        data["components"].remove(component)
        data["dependencies"] = [
            node for node in data["dependencies"] if node["ref"] != "hoimin-budget-math"
        ]
        for node in data["dependencies"]:
            if "hoimin-budget-math" in node["dependsOn"]:
                node["dependsOn"].remove("hoimin-budget-math")
    else:
        component["version"] = "9.9.9"


@pytest.mark.parametrize("kind", ["standalone", "wheel"])
def test_macos_sbom_environment_matches_actual_build_runner(kind: str) -> None:
    workflow = yaml.safe_load((sbom.ROOT / ".github/workflows/release.yml").read_text())
    expected = workflow["jobs"]["macos-wheel"]["runs-on"]

    actual = sbom.environment("macos-aarch64", kind)

    assert actual == expected


@pytest.mark.parametrize(
    ("platform", "target", "kind", "build_environment"),
    [
        (
            "windows-x86_64",
            "x86_64-pc-windows-msvc",
            "standalone",
            "windows-latest",
        ),
        ("windows-x86_64", "x86_64-pc-windows-msvc", "wheel", "windows-latest"),
        ("macos-aarch64", "aarch64-apple-darwin", "standalone", "macos-26"),
        ("macos-aarch64", "aarch64-apple-darwin", "wheel", "macos-26"),
        (
            "linux-x86_64",
            "x86_64-unknown-linux-gnu",
            "wheel",
            "ghcr.io/pyo3/maturin:v1.16.0 (manylinux2014)",
        ),
    ],
)
def test_finalized_sbom_records_independent_build_identity(
    tmp_path: Path, platform: str, target: str, kind: str, build_environment: str
) -> None:
    source_tree(tmp_path)
    asset = tmp_path / "artifact"
    asset.write_bytes(b"release artifact")
    raw = capture_file(tmp_path, target)

    path = sbom.finalize(tmp_path, raw, asset, platform, kind, "1.2.3", COMMIT)

    properties = json.loads(path.read_text(encoding="utf-8"))["metadata"]["properties"]
    assert {
        "name": "cdx:rustc:sbom:target:triple",
        "value": target,
    } in properties
    assert {
        "name": "hoimin:build-environment",
        "value": build_environment,
    } in properties


def test_capture_does_not_reuse_stale_sidecar_when_generator_emits_nothing(
    tmp_path: Path, mocker: MockerFixture
) -> None:
    source_tree(tmp_path)
    stale = tmp_path / "crates/hoimin-cli/hoimin-release-sbom.json"
    stale.parent.mkdir(parents=True)
    stale.write_text(json.dumps(raw_bom()), encoding="utf-8")
    output = tmp_path / "result.json"
    runner = create_autospec(
        capture_sbom.run,
        side_effect=[
            "cargo-cyclonedx-cyclonedx 0.5.10",
            "metadata fixture",
            "",
            "rustc fixture",
        ],
    )
    mocker.patch.object(capture_sbom, "run", runner)

    with pytest.raises(FileNotFoundError):
        capture_sbom.capture(tmp_path, "x86_64-unknown-linux-gnu", output)

    assert not output.exists()
    assert not stale.exists()
    assert runner.call_count == 3


def test_capture_rejects_unpinned_generator_and_cleans_stale_sidecars(
    tmp_path: Path, mocker: MockerFixture
) -> None:
    original_run_spec = capture_sbom.run
    source_tree(tmp_path)
    before = (tmp_path / "Cargo.lock").read_bytes()
    stale = tmp_path / "crates/hoimin-cli/hoimin-release-sbom.json"
    stale.parent.mkdir(parents=True, exist_ok=True)
    stale.write_text("stale", encoding="utf-8")
    mocker.patch.object(
        capture_sbom,
        "run",
        create_autospec(
            original_run_spec, side_effect=lambda *_args: "unexpected version"
        ),
    )
    output = tmp_path / "result.json"

    with pytest.raises(ValueError, match="unexpected SBOM generator"):
        capture_sbom.capture(tmp_path, "x86_64-unknown-linux-gnu", output)

    assert not output.exists()
    assert not stale.exists()
    assert (tmp_path / "Cargo.lock").read_bytes() == before


def test_capture_uses_private_lock_when_generator_fails(
    tmp_path: Path, mocker: MockerFixture
) -> None:
    original_run_spec = capture_sbom.run
    source_tree(tmp_path)
    lock = tmp_path / "Cargo.lock"
    before = lock.read_bytes()

    def command(workspace: Path, *args: str) -> str:
        if args == ("cargo", "cyclonedx", "--version"):
            return f"cargo-cyclonedx-cyclonedx {capture_sbom.GENERATOR_VERSION}"
        (workspace / "Cargo.lock").unlink()
        msg = "generator failed"
        raise OSError(msg)

    mocker.patch.object(
        capture_sbom, "run", create_autospec(original_run_spec, side_effect=command)
    )
    output = tmp_path / "result.json"
    with pytest.raises(OSError, match="generator failed"):
        capture_sbom.capture(tmp_path, "x86_64-unknown-linux-gnu", output)

    assert lock.read_bytes() == before
    assert not output.exists()


def test_duplicate_sbom_properties_are_rejected() -> None:
    with pytest.raises(ValueError, match="duplicate SBOM property"):
        sbom.properties(
            [{"name": "key", "value": "one"}, {"name": "key", "value": "two"}]
        )


@pytest.mark.parametrize("kind", ["standalone", "wheel"])
def test_sbom_cli_binds_selected_asset(
    tmp_path: Path, mocker: MockerFixture, kind: str
) -> None:
    source_tree(tmp_path)
    name = (
        "hoimin-1.2.3-py3-none-manylinux_2_17_x86_64.manylinux2014_x86_64.whl"
        if kind == "wheel"
        else "hoimin-v1.2.3-linux-x86_64.tar.gz"
    )
    asset = tmp_path / name
    asset.write_bytes(b"release asset")
    raw = capture_file(tmp_path, "x86_64-unknown-linux-gnu")
    mocker.patch.object(
        sys,
        "argv",
        [
            "sbom",
            "--root",
            str(tmp_path),
            "--raw",
            str(raw),
            "--directory",
            str(tmp_path),
            "--platform",
            "linux-x86_64",
            "--kind",
            kind,
            "--version",
            "1.2.3",
            "--commit",
            COMMIT,
        ],
    )
    sbom.main()
    output = tmp_path / sbom.filename("1.2.3", "linux-x86_64", kind)
    sbom.validate(output, asset, "linux-x86_64", kind, "1.2.3", COMMIT)
    assert not output.with_suffix(".tmp").exists()


def test_capture_cli_writes_validated_generator_output(
    tmp_path: Path,
    cargo_capture: Callable[[bytes], Mock],
    mocker: MockerFixture,
) -> None:
    source_tree(tmp_path)
    before = (tmp_path / "Cargo.lock").read_bytes()
    cargo_capture(before)
    output = tmp_path / "nested/result.json"
    mocker.patch.object(
        sys,
        "argv",
        [
            "capture-sbom",
            "--root",
            str(tmp_path),
            "--target",
            "x86_64-unknown-linux-gnu",
            "--output",
            str(output),
        ],
    )
    capture_sbom.main()
    result = json.loads(output.read_text(encoding="utf-8"))
    assert result["lock_sha256"] == hashlib.sha256(before).hexdigest()
    assert result["bom"] == raw_bom()
    assert (tmp_path / "Cargo.lock").read_bytes() == before
