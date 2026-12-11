from __future__ import annotations

import hashlib
import json
import os
import re
import shlex
import sys
from itertools import takewhile
from pathlib import Path
from typing import TypedDict
from unittest.mock import patch

import pytest
import yaml
from sbom_fixtures import COMMIT, attach_sboms
from test_release import command, release_assets

from tools import release

ROOT = Path(__file__).resolve().parents[1]
VERSION = "1.2.3"
OUTPUT_REFERENCE = re.compile(r"\$\{\{ steps\.[\w-]+\.outputs\.([\w-]+) \}\}")


class SubjectChanges(TypedDict, total=False):
    before_capture: dict[str, str]
    before_aggregate: dict[str, str]
    before_wheels: dict[str, str]
    before_verify: dict[str, str]


class Observation(TypedDict):
    captured: bool
    signed: list[dict[str, str]]
    verified: bool


class Fixture(TypedDict):
    schema: int
    mode: str
    changes: SubjectChanges
    expected: Observation


def cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/release-attestation.jsonl"
    rows = map(json.loads, corpus.read_text(encoding="utf-8").splitlines())
    return [pytest.param(row, id=row["id"]) for row in rows]


def digest(path: Path) -> str:
    return "sha256:" + hashlib.sha256(path.read_bytes()).hexdigest()


def read_outputs(path: Path) -> dict[str, str]:
    result: dict[str, str] = {}
    lines = iter(path.read_text().splitlines())
    for line in lines:
        key, separator, marker = line.partition("<<")
        if separator:
            result[key] = "\n".join(
                takewhile(lambda item, end=marker: item != end, lines)
            )
        else:
            key, value = line.split("=", 1)
            result[key] = value
    return result


def apply_changes(
    directory: Path, original: dict[str, bytes], changes: dict[str, str]
) -> None:
    for name, edit in changes.items():
        path = directory / name
        if edit == "missing":
            path.unlink()
        elif edit == "replacement":
            path.write_bytes(original[name] + b"local replacement after verification")
        elif edit == "original":
            path.write_bytes(original[name])
        else:
            assert edit.startswith("from:")
            path.write_bytes(original[edit.removeprefix("from:")])


def resolve_inputs(inputs: dict[str, str], outputs: dict[str, str]) -> dict[str, str]:
    return {
        name: OUTPUT_REFERENCE.sub(lambda match: outputs[match[1]], value)
        for name, value in inputs.items()
    }


def signing_subjects(root: Path, inputs: dict[str, str]) -> dict[str, str]:
    # Replay the checksum, named digest, and file path inputs of pinned actions/attest.
    if "subject-path" in inputs:
        return {path.name: digest(path) for path in root.glob(inputs["subject-path"])}
    if "subject-checksums" in inputs:
        return {
            name: "sha256:" + sha256
            for sha256, name in (
                line.split("  ", 1) for line in inputs["subject-checksums"].splitlines()
            )
        }
    assert inputs.keys() == {"subject-name", "subject-digest"}
    return {inputs["subject-name"]: inputs["subject-digest"]}


def stage_tools(root: Path) -> Path:
    executable = shlex.quote(sys.executable)
    bin_dir = root / "bin"
    bin_dir.mkdir()
    uv = bin_dir / "uv"
    uv.write_text(f'#!/bin/bash\nshift 4\nexec {executable} "$@"\n')
    gh = bin_dir / "gh"
    fixture = ROOT / "tests/github_release_attestation_fixture.py"
    gh.write_text(f'#!/bin/bash\nexec {executable} {shlex.quote(str(fixture))} "$@"\n')
    for tool in (uv, gh):
        tool.chmod(0o700)
    (root / "tools").symlink_to(ROOT / "tools", target_is_directory=True)
    return bin_dir


def replay(root: Path, changes: SubjectChanges) -> tuple[Observation, dict[str, str]]:
    workflow = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())
    steps = workflow["jobs"]["attest"]["steps"]
    check = next(
        step for step in steps if step.get("name") == "Verify unchanged release assets"
    )
    signing = [
        step["with"]
        for step in steps
        if step.get("uses", "").startswith("actions/attest@")
    ]
    verification = next(
        step
        for step in steps
        if step.get("name") == "Verify provenance and rejection policies"
    )

    directory = root / "dist"
    directory.mkdir()
    assets = release_assets(directory)
    attach_sboms(assets)
    release.checksums(directory, VERSION, COMMIT)
    original = {path.name: path.read_bytes() for path in directory.iterdir()}
    original_digests = {path.name: digest(path) for path in directory.iterdir()}
    apply_changes(directory, original, changes.get("before_capture", {}))
    output = root / "outputs"
    env = {
        "PATH": str(stage_tools(root)) + os.pathsep + os.environ["PATH"],
        "VERSION": VERSION,
        "COMMIT": COMMIT,
        "VALIDATED_MANIFEST_SHA256": original_digests["SHA256SUMS"].removeprefix(
            "sha256:"
        ),
        "GITHUB_OUTPUT": str(output),
    }
    with patch.dict(os.environ, env):
        result = command("bash", "-e", "-o", "pipefail", "-c", check["run"], cwd=root)
    if result.returncode != 0:
        assert not output.exists() or not output.read_bytes()
        return {"captured": False, "signed": [], "verified": False}, original_digests

    outputs = read_outputs(output) if output.exists() else {}
    apply_changes(directory, original, changes.get("before_aggregate", {}))
    aggregate, *wheel_inputs = [resolve_inputs(inputs, outputs) for inputs in signing]
    signed_all = signing_subjects(root, aggregate)
    apply_changes(directory, original, changes.get("before_wheels", {}))
    signed_wheels = [signing_subjects(root, inputs) for inputs in wheel_inputs]
    apply_changes(directory, original, changes.get("before_verify", {}))
    bundle = root / "bundle.json"
    bundle.write_text(json.dumps(signed_all))
    (root / "provenance").mkdir()
    runner = root / "runner"
    runner.mkdir()
    with patch.dict(
        os.environ,
        {
            **env,
            "GH_REPO": "owner/project",
            "BUNDLE": str(bundle),
            "SOURCE_SHA": COMMIT,
            "WORKFLOW_SHA": COMMIT,
            "RUNNER_TEMP": str(runner),
            **{
                name: value
                for name, value in resolve_inputs(
                    verification["env"], outputs | {"bundle-path": str(bundle)}
                ).items()
                if name == "SUBJECT_CHECKSUMS"
            },
        },
    ):
        result = command(
            "bash", "-e", "-o", "pipefail", "-c", verification["run"], cwd=root
        )
    # The mocked subprocess must run successfully enough to perform its checks.
    assert "Traceback" not in result.stderr, result.stderr
    return {
        "captured": True,
        "signed": [signed_all, *signed_wheels],
        "verified": result.returncode == 0,
    }, original_digests


@pytest.mark.skipif(
    os.name != "posix", reason="GitHub attestation job uses Ubuntu bash"
)
@pytest.mark.parametrize("fixture", cases())
def test_attestation_signs_only_subjects_from_verification(
    tmp_path: Path, fixture: Fixture
) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    observed, original = replay(tmp_path, fixture["changes"])
    expected = fixture["expected"]
    signing = []
    for subjects in expected["signed"]:
        assert all(recorded == "original" for recorded in subjects.values())
        signing.append({name: original[name] for name in subjects})
    assert observed == {**expected, "signed": signing}
