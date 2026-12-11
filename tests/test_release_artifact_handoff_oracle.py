from __future__ import annotations

import hashlib
import json
import os
import re
import sys
import zipfile
from collections.abc import Callable
from pathlib import Path
from typing import Any, TypedDict

import pytest
import yaml
from sbom_fixtures import attach_sboms
from test_pypi_artifact_handoff_oracle import UPSTREAM_SOURCES
from test_release import command, release_assets

from tools.release import checksums

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/release.yml"
BUILDERS = ("windows-wheel", "linux-wheel", "macos-wheel")
CONSUMERS = ("archive-smoke", "linux-abi", "attest", "publish")
SLOTS = {producer: slot for slot, producer in enumerate((*BUILDERS, "validate"), 1)}
UPLOAD = "actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9"
DOWNLOAD = "actions/download-artifact@9000827ccba6bdab643e8b6fd33ac0654aef8333"
ATTEMPT_SUFFIX = "-${{ github.run_attempt }}"
MISSING = "missing-artifact-id"
INPUT = re.compile(
    r"\$\{\{ needs\.([a-z-]+)\.outputs\.artifact-id \|\| 'missing-artifact-id' \}\}"
)


@pytest.fixture
def release_jobs() -> dict[str, Any]:
    return yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]


def downloads(job: dict[str, Any]) -> list[dict[str, Any]]:
    return [step["with"] for step in job["steps"] if step.get("uses") == DOWNLOAD]


def producers(job: dict[str, Any], *, raw: bool = False) -> list[str]:
    settings = (
        {"path": "release-archive", "skip-decompress": True}
        if raw
        else {"path": "dist"}
    )
    result: list[str] = []
    for inputs in downloads(job):
        expression = inputs["artifact-ids"]
        assert inputs == {"artifact-ids": expression, **settings}
        assert isinstance(expression, str)
        match = INPUT.fullmatch(expression)
        assert match is not None
        result.append(match[1])
    return result


def test_release_jobs_download_artifacts_from_exact_producer_outputs(
    release_jobs: dict[str, Any],
) -> None:
    for name in (*BUILDERS, "validate"):
        job = release_jobs[name]
        upload = next(step for step in job["steps"] if step.get("id") == "upload")
        assert upload["uses"] == UPLOAD
        assert upload["with"]["path"] == "dist/*"
        assert upload["with"]["if-no-files-found"] == "error"
        assert (
            job["outputs"]["artifact-id"] == "${{ steps.upload.outputs.artifact-id }}"
        )
    assert producers(release_jobs["validate"]) == list(BUILDERS)
    assert release_jobs["validate"]["outputs"]["artifact-digest"] == (
        "${{ steps.upload.outputs.artifact-digest }}"
    )
    for name in CONSUMERS:
        job = release_jobs[name]
        assert producers(job, raw=True) == ["validate"]
        steps = job["steps"]
        download = next(
            i for i, step in enumerate(steps) if step.get("uses") == DOWNLOAD
        )
        verify = steps[download + 1]
        assert verify["env"] == {
            "ARTIFACT_PYTHON": "python",
            "ARTIFACT_DIGEST": "${{ needs.validate.outputs.artifact-digest }}",
        }
        assert verify["name"] == "Verify and unpack validated artifact"
        assert verify["run"] == release_jobs["pypi-publish"]["steps"][1]["run"]
        assert "if" not in verify
        assert not verify.get("continue-on-error", False)
        assert download + 1 < next(
            i
            for i, step in enumerate(steps)
            if step.get("name") == "Verify unchanged release assets"
        )
    for name in (*BUILDERS, "validate", "archive-smoke", "linux-abi", "attest"):
        for step in release_jobs[name]["steps"]:
            if step.get("uses") == UPLOAD:
                settings = step["with"]
                assert settings["name"].endswith(ATTEMPT_SUFFIX)
                assert settings.get("overwrite", False) is False


def cases(mode: str = "internal-fixture") -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/release-artifact-handoff.jsonl"
    rows = map(json.loads, corpus.read_text(encoding="utf-8").splitlines())
    return [pytest.param(row, id=row["id"]) for row in rows if row["mode"] == mode]


type Download = tuple[str, int | None]
type SelectArtifact = Callable[[dict[str, Any], dict[int, str]], Download]


def replay(
    jobs: dict[str, Any], events: list[dict[str, Any]], select: SelectArtifact
) -> list[object]:
    store: dict[int, str] = {}
    receipts: dict[str, tuple[bool, int | None]] = {}
    observations: list[object] = []
    for event in events:
        if event["event"] == "expire":
            del store[event["id"]]
            observations.append(None)
        elif event["event"] == "upload":
            job = event["job"]
            attempt = event["attempt"]
            upload = next(
                step for step in jobs[job]["steps"] if step.get("id") == "upload"
            )
            name = upload["with"]["name"].replace(
                "${{ github.run_attempt }}", str(attempt)
            )
            artifact_id = 10 * attempt + SLOTS[job]
            outcome = "conflict" if name in store.values() else event["reply"]
            if outcome not in {"refused", "conflict"}:
                store[artifact_id] = name
            receipts[job] = (
                outcome in {"acknowledged", "missing_output"},
                artifact_id if outcome == "acknowledged" else None,
            )
            observations.append({"artifact": name, "result": outcome})
        else:
            assert event["event"] == "download"
            job = jobs[event["job"]]
            needed = producers(job, raw=event["job"] != "validate")
            assert set(needed) <= set(job["needs"])
            if not all(receipts[producer][0] for producer in needed):
                observations.append(None)
                continue
            selected = []
            for producer, settings in zip(needed, downloads(job), strict=True):
                artifact_id = receipts[producer][1]
                inputs = {
                    **settings,
                    "artifact-ids": MISSING
                    if artifact_id is None
                    else str(artifact_id),
                }
                outcome, received_id = select(inputs, store)
                selected.append([outcome, received_id])
                if outcome != "downloaded":
                    break
            observations.append(selected)
    return observations


def local_selection(inputs: dict[str, Any], store: dict[int, str]) -> Download:
    value = inputs["artifact-ids"]
    if value == MISSING:
        return "missing_output", None
    artifact_id = int(value)
    return ("downloaded" if artifact_id in store else "not_found"), artifact_id


@pytest.mark.parametrize("case", cases())
def test_release_artifact_receipts_match_lean(
    case: dict[str, Any], release_jobs: dict[str, Any]
) -> None:
    assert case["schema"] == 1
    assert case["mode"] == "internal-fixture"
    assert replay(release_jobs, case["events"], local_selection) == case["expected"]


@pytest.fixture
def action_source() -> Path:
    configured = os.environ.get("HOIMIN_ARTIFACT_REPLAY_ROOT", "")
    if not configured:
        pytest.skip("pinned download action required for the upstream replay")
    upstream = Path(configured).resolve()
    for filename, digest in UPSTREAM_SOURCES.items():
        assert hashlib.sha256((upstream / filename).read_bytes()).hexdigest() == digest
    return upstream


def pinned_selection(
    upstream: Path, inputs: dict[str, Any], store: dict[int, str], tmp_path: Path
) -> dict[str, Any]:
    plan = tmp_path / "artifact-inputs.json"
    plan.write_text(
        json.dumps(
            {
                # The runner exposes Boolean action inputs as lowercase strings.
                "inputs": {
                    key: str(value).lower() if isinstance(value, bool) else value
                    for key, value in inputs.items()
                },
                "artifacts": [
                    {"id": artifact_id, "name": name}
                    for artifact_id, name in store.items()
                ],
            }
        ),
        encoding="utf-8",
    )
    result = command(
        "node",
        str(ROOT / "tests/fixtures/release-artifact-selection-replay.mts"),
        str(upstream),
        str(plan),
        cwd=tmp_path,
    )
    assert result.returncode == 0, result.stderr
    return json.loads(result.stdout)


@pytest.mark.parametrize("case", cases())
def test_pinned_release_artifact_selection_matches_lean(
    case: dict[str, Any],
    release_jobs: dict[str, Any],
    action_source: Path,
    tmp_path: Path,
) -> None:
    def select(inputs: dict[str, Any], store: dict[int, str]) -> Download:
        observed = pinned_selection(action_source, inputs, store, tmp_path)
        argument = inputs["artifact-ids"]
        if argument == MISSING:
            assert observed["requested"] == []
            assert "Invalid artifact ID" in observed["failure"]
            return "missing_output", None
        requested_id = int(argument)
        if failure := observed.get("failure"):
            assert observed["requested"] == []
            assert "None of the provided artifact IDs were found" in failure
            return "not_found", requested_id
        assert observed["requested"] == [requested_id]
        assert not observed["warnings"]
        return "downloaded", requested_id

    assert replay(release_jobs, case["events"], select) == case["expected"]


def test_pinned_multi_id_download_can_omit_a_required_platform(
    action_source: Path, tmp_path: Path
) -> None:
    observed = pinned_selection(
        action_source,
        {"artifact-ids": "11,22,13", "merge-multiple": "true", "path": "dist"},
        {11: "release-windows-x86_64-1", 13: "release-macos-aarch64-1"},
        tmp_path,
    )
    assert observed == {
        "requested": [11, 13],
        "warnings": ["Could not find the following artifact IDs: 22"],
    }


def pypi_receipt_cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/pypi-artifact-handoff.jsonl"
    rows = map(json.loads, corpus.read_text(encoding="utf-8").splitlines())
    return [
        pytest.param(row, id=row["id"])
        for row in rows
        if row["mode"] == "artifact-receipt"
    ]


def pypi_reads(
    release_jobs: dict[str, Any], case: dict[str, Any]
) -> list[tuple[dict[str, Any], dict[int, str], dict[str, Any]]]:
    assert case["schema"] == 1
    reads = []
    for index in ("testpypi", "pypi"):
        for job, available, expected in (
            (index + "-inspect", "before", "inspection"),
            (index + "-publish", "after", "publication"),
            (index, "after", "publication"),
        ):
            assert producers(release_jobs[job], raw=True) == ["pypi-prepare"]
            (inputs,) = downloads(release_jobs[job])
            value = case["receipt"]
            resolved = {
                **inputs,
                "artifact-ids": MISSING if value is None else str(value),
            }
            store = {item["id"]: item["name"] for item in case[available]}
            reads.append((resolved, store, case[expected]))
    return reads


@pytest.mark.parametrize("case", pypi_receipt_cases())
def test_pypi_artifact_receipts_match_lean(
    case: dict[str, Any], release_jobs: dict[str, Any]
) -> None:
    for inputs, store, expected in pypi_reads(release_jobs, case):
        status, selected = local_selection(inputs, store)
        assert {
            "status": status,
            "requested": [selected] if status == "downloaded" else [],
        } == expected


def observe_pinned_selection(observed: dict[str, Any]) -> dict[str, Any]:
    status = "downloaded"
    if failure := observed.get("failure"):
        if "Invalid artifact ID" in failure:
            status = "missing_output"
        elif "None of the provided artifact IDs" in failure or "not found" in failure:
            status = "not_found"
        else:
            pytest.fail(failure)
    assert not observed["warnings"]
    return {"status": status, "requested": observed["requested"]}


@pytest.mark.parametrize("case", pypi_receipt_cases())
def test_pinned_pypi_artifact_receipts_match_lean(
    case: dict[str, Any],
    release_jobs: dict[str, Any],
    action_source: Path,
    tmp_path: Path,
) -> None:
    for inputs, store, expected in pypi_reads(release_jobs, case):
        observed = pinned_selection(action_source, inputs, store, tmp_path)
        assert observe_pinned_selection(observed) == expected

    after = {item["id"]: item["name"] for item in case["after"]}
    by_name = {"name": case["name"], "path": "dist"}
    observed = pinned_selection(action_source, by_name, after, tmp_path)
    assert observe_pinned_selection(observed) == case["by_name_after"]


class ReceiptCase(TypedDict):
    receipt: str | None
    downloaded: str | None
    expected: str
    checksums_only: str


def release_zip(source: Path, output: Path) -> None:
    with zipfile.ZipFile(output, "w", compression=zipfile.ZIP_DEFLATED) as bundle:
        for file in sorted(source.iterdir()):
            bundle.write(file, file.name)


@pytest.mark.parametrize("case", cases("validated-archive-digest"))
def test_release_archive_digest_and_checksums_match_lean(
    case: ReceiptCase,
    release_jobs: dict[str, Any],
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    version, commit = "1.2.3", "a" * 40
    paths = {}
    for variant in ("validated", "consistent"):
        source = tmp_path / variant
        source.mkdir()
        assets = release_assets(source)
        if variant == "consistent":
            assets[0].write_bytes(b"different standalone archive")
        attach_sboms(assets)
        checksums(source, version, commit, verify=False)
        paths[variant] = tmp_path / f"{variant}.zip"
        release_zip(source, paths[variant])

    consistent = tmp_path / "consistent"
    (consistent / "SHA256SUMS").write_bytes(
        (tmp_path / "validated" / "SHA256SUMS").read_bytes()
    )
    paths["stale"] = tmp_path / "stale.zip"
    release_zip(consistent, paths["stale"])

    downloaded = case["downloaded"]
    if downloaded is not None:
        target = tmp_path / "checksums-only"
        with zipfile.ZipFile(paths[downloaded]) as archive:
            archive.extractall(target)
        if case["checksums_only"] == "accepted":
            checksums(target, version, commit, verify=True)
        else:
            with pytest.raises(ValueError, match="SHA256SUMS does not match"):
                checksums(target, version, commit, verify=True)
    else:
        assert case["checksums_only"] == "missing_archive"

    receipt = case["receipt"]
    monkeypatch.setenv("ARTIFACT_PYTHON", sys.executable)
    monkeypatch.setenv(
        "ARTIFACT_DIGEST",
        hashlib.sha256(paths[receipt].read_bytes()).hexdigest()
        if receipt is not None
        else "",
    )
    for consumer in CONSUMERS:
        job_dir = tmp_path / consumer
        (job_dir / "release-archive").mkdir(parents=True)
        if downloaded is not None:
            (job_dir / "release-archive" / "artifact").write_bytes(
                paths[downloaded].read_bytes()
            )
        step = next(
            step
            for step in release_jobs[consumer]["steps"]
            if step.get("name") == "Verify and unpack validated artifact"
        )
        result = command("bash", "-e", "-c", step["run"], cwd=job_dir)
        if case["expected"] == "accepted":
            assert result.returncode == 0, result.stderr
            checksums(job_dir / "dist", version, commit, verify=True)
        else:
            assert result.returncode != 0
            assert not (job_dir / "dist").exists()
            diagnostic = {
                "digest_error": "digest differs from the upload receipt",
                "missing_archive": "Expected exactly one regular release artifact",
            }[case["expected"]]
            assert diagnostic in result.stderr
