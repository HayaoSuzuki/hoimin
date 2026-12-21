from __future__ import annotations

import json
import os
import shlex
import subprocess
import sys
import zipfile
from pathlib import Path
from typing import TypedDict
from unittest.mock import patch

import pytest
import yaml
from github_release_gh_fixture import TagObservation, encode_state
from pypi_release_source_fixture import (
    GIT,
    TAG_OBJECT,
    SourceSnapshot,
    Transfer,
    WheelChange,
)
from test_pypi_release import PLATFORMS, write_checksums, write_wheel
from test_release import command
from test_release_dispatch_oracle import init_history

from tools.pypi_release import sha256

ROOT = Path(__file__).resolve().parents[1]
RELEASES = "repos/HayaoSuzuki/hoimin/releases"


class Scenario(TypedDict):
    initial: SourceSnapshot
    final: SourceSnapshot
    transfer: Transfer
    remote_tag: TagObservation
    pin_manifest: bool
    replace_local_manifest: bool
    prepared_wheel_change: WheelChange
    downloads: list[int]
    read_final: bool
    read_tag: bool
    succeeded: bool


def cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/github-release-publication.jsonl"
    rows = map(json.loads, corpus.read_text(encoding="utf-8").splitlines())
    result: list[object] = []
    for row in rows:
        if row["mode"] != "pypi-source":
            continue
        row["initial"] = SourceSnapshot(row["initial"])
        row["final"] = SourceSnapshot(row["final"])
        row["transfer"] = Transfer(row["transfer"])
        row["remote_tag"] = TagObservation(row["remote_tag"])
        row["prepared_wheel_change"] = WheelChange(row["prepared_wheel_change"])
        result.append(pytest.param(row, id=row["id"]))
    assert result
    return result


def run_prepare(tmp_path: Path, case: Scenario) -> subprocess.CompletedProcess[str]:
    assets = tmp_path / "fixture-assets"
    assets.mkdir()
    for platform in PLATFORMS:
        write_wheel(assets / f"hoimin-1.2.3-py3-none-{platform}.whl")
    write_checksums(assets)
    manifest_pin = sha256(assets / "SHA256SUMS") if case["pin_manifest"] else ""
    match case["initial"]:
        case SourceSnapshot.REPLACEMENT:
            with zipfile.ZipFile(min(assets.glob("*.whl")), "a") as wheel:
                wheel.writestr("hoimin/rebuild_marker.py", "generation = 2\n")
            write_checksums(assets)
        case _:
            pass
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    for executable in ("gh", "uv"):
        launcher = shlex.join(
            [
                sys.executable,
                str(ROOT / "tests/pypi_release_source_fixture.py"),
                executable,
            ]
        )
        program = fake_bin / executable
        program.write_text(f'#!/bin/bash\nexec {launcher} "$@"\n')
        program.chmod(0o755)
    jobs = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())["jobs"]
    script = next(
        step["run"]
        for step in jobs["pypi-prepare"]["steps"]
        if step.get("id") == "prepare"
    )
    environment = {
        "PATH": str(fake_bin) + os.pathsep + os.environ["PATH"],
        "PYTHONPATH": os.pathsep.join(
            [str(ROOT), str(ROOT / "tests"), os.environ.get("PYTHONPATH", "")]
        ),
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": os.devnull,
        "GH_REPO": "HayaoSuzuki/hoimin",
        "MANUAL_TAG": "v1.2.3",
        "EXPECTED_COMMIT": "",
        "EXPECTED_MANIFEST_SHA256": manifest_pin,
        "GITHUB_OUTPUT": str(tmp_path / "job-outputs"),
        "GITHUB_RUN_ID": "123",
        "GITHUB_RUN_ATTEMPT": "1",
    }
    with patch.dict(os.environ, environment):
        history = init_history(tmp_path)
        (tmp_path / "release-case.json").write_text(
            json.dumps(
                {**case, "checkout_commit": history[1], "other_commit": history[2]},
                default=encode_state,
            )
        )
        return command("bash", "-e", "-o", "pipefail", "-c", script, cwd=tmp_path)


@pytest.mark.skipif(os.name != "posix", reason="PyPI preparation uses Ubuntu Bash")
@pytest.mark.parametrize("scenario", cases())
def test_pypi_source_and_downloads_match_lean(
    tmp_path: Path, scenario: Scenario
) -> None:
    result = run_prepare(tmp_path, scenario)
    assert (result.returncode == 0) == scenario["succeeded"], result.stderr

    log = tmp_path / "github-calls.jsonl"
    calls = [json.loads(line) for line in log.read_text().splitlines()]
    expected = [["api", "--method", "GET", f"{RELEASES}/tags/v1.2.3"]]
    expected.extend(
        [
            "api",
            "--method",
            "GET",
            "-H",
            "Accept: application/octet-stream",
            f"{RELEASES}/assets/{asset_id}",
        ]
        for asset_id in scenario["downloads"]
    )
    if scenario["read_final"]:
        expected.append(["api", "--method", "GET", f"{RELEASES}/42"])
    if scenario["read_tag"]:
        expected.append(["api", "--method", "GET", f"{GIT}/ref/tags/v1.2.3"])
        match scenario["remote_tag"]:
            case TagObservation.ANNOTATED:
                expected.append(["api", "--method", "GET", f"{GIT}/tags/{TAG_OBJECT}"])
            case _:
                pass
    assert calls == expected
    dist = tmp_path / "dist"
    outputs = tmp_path / "job-outputs"
    if scenario["succeeded"]:
        assert outputs.read_text().startswith("tag=v1.2.3\n")
        wheels = list((tmp_path / "fixture-assets").glob("*.whl"))
        assert len(list(dist.glob("*.attestation"))) == len(wheels)
        assert {wheel.name: wheel.read_bytes() for wheel in dist.glob("*.whl")} == {
            wheel.name: wheel.read_bytes() for wheel in wheels
        }
    else:
        assert not dist.exists()
        assert not outputs.exists()
        assert_failed_preparation(scenario, tmp_path, result.stderr)


def assert_failed_preparation(scenario: Scenario, tmp_path: Path, stderr: str) -> None:
    match scenario:
        case {"final": SourceSnapshot.PRERELEASE, "read_final": True}:
            assert "expected a matching published" in stderr
        case _:
            pass
    match scenario:
        case {"pin_manifest": True, "initial": SourceSnapshot.REPLACEMENT} | {
            "pin_manifest": True,
            "replace_local_manifest": True,
        }:
            assert "SHA256SUMS differs from the published release manifest" in stderr
            assert not (tmp_path / "signature-calls.jsonl").exists()
        case _:
            pass
    match scenario["prepared_wheel_change"]:
        case WheelChange.NONE:
            pass
        case WheelChange.AFTER_PREPARATION:
            assert "prepared wheel differs from SHA256SUMS" in stderr
            assert not (tmp_path / "signature-calls.jsonl").exists()
        case WheelChange.WHILE_FETCHING_ATTESTATION:
            assert "Missing original single-wheel build attestation" in stderr
            signature_calls = [
                json.loads(line)
                for line in (tmp_path / "signature-calls.jsonl")
                .read_text()
                .splitlines()
            ]
            assert [args[:2] for args in signature_calls] == [
                ["attestation", "download"]
            ]
