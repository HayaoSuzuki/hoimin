from __future__ import annotations

import json
import os
import re
import shutil
from pathlib import Path
from typing import TypedDict

import pytest
from pytest_mock import MockerFixture

from tools import sbom
from tools.pypi_release import prepare_wheels
from tools.release import (
    RELEASE_PLATFORMS,
    assemble_platform_artifacts,
    attestation_inputs,
    checksums,
    release_package_names,
)

ROOT = Path(__file__).resolve().parents[1]


class Assembly(TypedDict, total=False):
    kind: str
    platform: str
    publishable: bool
    wheels: list[str]


class Preparation(TypedDict, total=False):
    kind: str
    version: str
    wheels: list[str]


class Fixture(TypedDict):
    schema: int
    mode: str
    id: str
    version: str
    tag: str
    metadata: str
    names: list[str]
    assembly: Assembly
    pypi_posix: Preparation
    pypi_insensitive: Preparation


def admission_cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/release-admission.jsonl"
    cases = [
        json.loads(line) for line in corpus.read_text(encoding="utf-8").splitlines()
    ]
    return [pytest.param(case, id=case["id"]) for case in cases]


def write_inventory(directory: Path, names: list[str]) -> None:
    directory.mkdir()
    assert len(set(names)) == len(names)
    sidecar = json.dumps(
        {
            "metadata": {
                "properties": [{"name": "hoimin:lock:sha256", "value": "0" * 64}]
            }
        }
    )
    for name in names:
        (directory / name).write_text(
            sidecar if name.endswith(".cdx.json") else "fixture\n"
        )


def check_assembly(tmp_path: Path, fixture: Fixture, mocker: MockerFixture) -> None:
    directory = tmp_path / "assembly"
    write_inventory(directory, fixture["names"])
    selected_wheels = []

    def record_pair(
        report: Path,
        asset: Path,
        _platform: str,
        kind: str,
        _version: str,
        _commit: str,
        *,
        directory_fd: int | None = None,
    ) -> sbom.ValidatedPair:
        if kind == "wheel":
            selected_wheels.append(asset.name)
        return sbom.ValidatedPair(
            report_digest=sbom.digest(report, directory_fd=directory_fd),
            asset_digest=sbom.digest(asset, directory_fd=directory_fd),
            lock_digest="0" * 64,
        )

    manifest = directory / "SHA256SUMS"
    before = manifest.read_bytes() if manifest.exists() else None
    expected = fixture["assembly"]
    mocker.patch.object(sbom, "validate", autospec=True, side_effect=record_pair)
    if expected["kind"] == "admitted":
        checksums(directory, fixture["version"], "a" * 40)
        assert selected_wheels == expected["wheels"]
        assert {
            line.split("  ", 1)[1] for line in manifest.read_text().splitlines()
        } == set(fixture["names"]) - {"SHA256SUMS"}
        check_publication(tmp_path, directory, fixture, manifest.read_bytes())
    else:
        platform = expected.get("platform", "")
        diagnostics = {
            "invalid_version": "invalid release version:",
            "wheel_count": f"expected exactly one wheel for {platform}",
            "unexpected_assets": "unexpected release assets:",
        }
        with pytest.raises(ValueError, match=re.escape(diagnostics[expected["kind"]])):
            checksums(directory, fixture["version"], "a" * 40)
        assert selected_wheels == []
        assert (manifest.read_bytes() if manifest.exists() else None) == before


def check_pypi(tmp_path: Path, fixture: Fixture) -> None:
    directory = tmp_path / "download"
    # The manifest is the first read after the PyPI admission checks.
    write_inventory(
        directory, [name for name in fixture["names"] if name != "SHA256SUMS"]
    )
    metadata = tmp_path / "release.json"
    metadata.write_text(fixture["metadata"], encoding="utf-8")
    output = tmp_path / "dist"
    expected = fixture["pypi_insensitive" if os.name == "nt" else "pypi_posix"]
    if expected["kind"] == "admitted":
        assert expected["version"] == fixture["tag"][1:]
        assert (
            sorted(path.name for path in directory.glob("*.whl")) == expected["wheels"]
        )
        with pytest.raises(FileNotFoundError, match="SHA256SUMS"):
            prepare_wheels(fixture["tag"], metadata, directory, output)
    else:
        diagnostics: dict[str, tuple[type[Exception], str]] = {
            "invalid_tag": (ValueError, "expected stable vMAJOR.MINOR.PATCH tag"),
            "invalid_json": (json.JSONDecodeError, "Expecting property name"),
            "non_object": (AttributeError, "has no attribute 'get'"),
            "wrong_release": (
                ValueError,
                "expected a matching published, non-prerelease GitHub Release",
            ),
            "wrong_inventory": (
                ValueError,
                "expected exactly one Windows, manylinux and macOS wheel",
            ),
        }
        exception, diagnostic = diagnostics[expected["kind"]]
        with pytest.raises(exception, match=re.escape(diagnostic)):
            prepare_wheels(fixture["tag"], metadata, directory, output)
    assert not output.exists()


@pytest.mark.parametrize("fixture", admission_cases())
def test_release_and_pypi_admission_match_lean(
    tmp_path: Path, mocker: MockerFixture, fixture: Fixture
) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    check_assembly(tmp_path, fixture, mocker)
    check_pypi(tmp_path, fixture)


def check_publication(
    tmp_path: Path, directory: Path, fixture: Fixture, manifest: bytes
) -> None:
    version = fixture["version"]
    expected = fixture["assembly"]
    source = tmp_path / "platforms"
    output = tmp_path / "assembled"
    for platform in RELEASE_PLATFORMS:
        target = source / platform.name
        target.mkdir(parents=True)
        packages = release_package_names(version, platform, set(fixture["names"]))
        for kind, filename in packages.items():
            report = sbom.filename(version, platform.name, kind)
            shutil.copyfile(directory / filename, target / filename)
            shutil.copyfile(directory / report, target / report)

    if not expected["publishable"]:
        with pytest.raises(ValueError, match="wheel inventory"):
            assemble_platform_artifacts(source, output, version, "a" * 40)
        assert not output.exists()
        if "-dev." not in version:
            with pytest.raises(ValueError, match="wheel inventory"):
                attestation_inputs(manifest, version)
        return

    assert assemble_platform_artifacts(source, output, version, "a" * 40) == manifest
    assert (output / "SHA256SUMS").read_bytes() == manifest
    if "-dev." not in version:
        subjects = attestation_inputs(manifest, version).splitlines()
        assert {line.split("=", 1)[1] for line in subjects if "-name=" in line} == set(
            expected["wheels"]
        )
