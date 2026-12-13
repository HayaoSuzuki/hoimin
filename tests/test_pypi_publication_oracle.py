from __future__ import annotations

import json
import os
import shlex
import sys
from contextlib import chdir
from pathlib import Path
from typing import Literal, TypedDict
from unittest.mock import patch
from urllib.error import HTTPError

import pytest
import yaml
from test_pypi_index_verification_oracle import COMMIT, NAMES, TAG, IndexName
from test_pypi_propagation_oracle import Attempt, PropagationReplay
from test_pypi_provenance import build_attestation_bytes

from tools import pypi_provenance

ROOT = Path(__file__).resolve().parents[1]
JobResult = Literal["success", "failure", "skipped", "cancelled"]
IndexReply = Literal["present", "absent", "incomplete"]


class IndexPlan(TypedDict):
    inspection: IndexReply
    output_ok: bool
    publisher: JobResult
    upload_reply: Literal["accepted", "duplicate", "error"]
    verification: IndexReply


class Fixture(TypedDict):
    schema: int
    mode: str
    id: str
    preparation: JobResult
    cancelled: bool
    production: bool
    test: IndexPlan
    live: IndexPlan
    expected: dict[str, object]


class IndexObserved(TypedDict):
    inspection: JobResult
    published: str
    publisher: JobResult
    upload_attempted: bool
    verification: JobResult


def cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/pypi-publication.jsonl"
    rows = map(json.loads, corpus.read_text(encoding="utf-8").splitlines())
    return [pytest.param(row, id=row["id"]) for row in rows]


def upload_eligible(
    inspect: str, upload_steps: list[dict[str, object]], published: str
) -> bool:
    download, verify, upload = upload_steps
    assert str(download["uses"]).startswith("actions/download-artifact@")
    assert str(upload["uses"]).startswith("pypa/gh-action-pypi-publish@")
    assert not download.get("continue-on-error", False)
    assert not verify.get("continue-on-error", False)
    assert all(
        step["if"] == f"needs.{inspect}.outputs.published == 'false'"
        for step in upload_steps
    )
    return published == "published=false\n"


def invoke_release_cli(
    step: dict[str, object],
    index: IndexName,
    mode: Literal["inspect", "verify"],
) -> None:
    # Resolve only the three job inputs used by these commands. This invokes the
    # actual CLI without running a shell, workflow runner or publisher action.
    assert step["env"] == {
        "INDEX": index,
        "TAG": "${{ needs.pypi-prepare.outputs.tag }}",
        "COMMIT": "${{ needs.pypi-prepare.outputs.commit }}",
    }
    script = step["run"]
    assert isinstance(script, str)
    args = shlex.split(script)
    assert args[:8] == [
        "uv",
        "run",
        "--frozen",
        "--no-sync",
        "python",
        "-m",
        "tools.pypi_provenance",
        mode,
    ]
    inputs = {"$INDEX": index, "$TAG": TAG, "$COMMIT": COMMIT}
    with patch.object(
        sys, "argv", [args[6], *(inputs.get(arg, arg) for arg in args[7:])]
    ):
        pypi_provenance.main()


def run_command(  # noqa: PLR0913 -- Keep workflow inputs explicit.
    root: Path,
    step: dict[str, object],
    index: IndexName,
    mode: Literal["inspect", "verify"],
    reply: IndexReply,
    *,
    output_ok: bool = True,
) -> tuple[JobResult, str]:
    root.mkdir()
    directory = root / "dist"
    directory.mkdir()
    output = (root if output_ok else root / "missing-parent") / "job-outputs"
    attempt: Attempt = {
        "response": {
            "present": "verified",
            "absent": "metadata_404",
            "incomplete": "incomplete_inventory",
        }[reply],
        "duration": 601 if mode == "verify" and reply == "absent" else 0,
        "oversleep": 0,
        "start_lag": 0,
    }
    replay = PropagationReplay(directory, [attempt], index)
    for name in NAMES:
        wheel = directory / name
        wheel.with_suffix(".whl.slsa.attestation").write_bytes(
            build_attestation_bytes(name, wheel.read_bytes())
        )
    status: JobResult = "success"
    try:
        # The index instrumentation compares the relative CLI path with this directory.
        replay.directory = Path("dist")
        with (
            chdir(root),
            patch.dict(os.environ, GITHUB_OUTPUT=str(output)),
            replay.instrument_propagation(),
        ):
            invoke_release_cli(step, index, mode)
    except FileNotFoundError as error:
        if output_ok or error.filename != str(output):
            raise
        status = "failure"
    except HTTPError as error:
        if (
            mode != "verify"
            or reply != "absent"
            or replay.errors.get(error) != ("metadata_404", 0)
        ):
            raise
        status = "failure"
    except ValueError as error:
        if (
            reply != "incomplete"
            or str(error)
            != "Partial or mismatching index publication; refusing automatic repair"
        ):
            raise
        status = "failure"
    published = output.read_text(encoding="utf-8") if output.is_file() else ""
    assert replay.starts == [0]
    assert all(not path.exists() for path in replay.download_roots)
    return status, published


class WorkflowReplay:
    def __init__(self, root: Path, fixture: Fixture) -> None:
        self.root = root
        self.fixture = fixture
        self.jobs = yaml.safe_load(
            (ROOT / ".github/workflows/release.yml").read_text()
        )["jobs"]
        self.results: dict[str, JobResult] = {"pypi-prepare": fixture["preparation"]}

    def ready(self, job: str) -> bool:
        return all(self.results[need] == "success" for need in self.jobs[job]["needs"])

    def command(
        self,
        job: str,
        index: IndexName,
        mode: Literal["inspect", "verify"],
        reply: IndexReply,
        *,
        output_ok: bool = True,
    ) -> tuple[JobResult, str]:
        steps = self.jobs[job]["steps"]
        download = next(
            step
            for step in steps
            if step.get("uses", "").startswith("actions/download-artifact@")
        )
        assert "if" not in download
        assert download["with"] == {
            "artifact-ids": (
                "${{ needs.pypi-prepare.outputs.artifact-id || 'missing-artifact-id' }}"
            ),
            "path": "release-archive",
            "skip-decompress": True,
        }
        step = steps[-1]
        assert "if" not in step
        assert not step.get("continue-on-error", False)
        result, published = run_command(
            self.root / job, step, index, mode, reply, output_ok=output_ok
        )
        self.results[job] = result
        return result, published

    def check_index(self, index: IndexName, plan: IndexPlan) -> IndexObserved:
        inspect = index + "-inspect"
        publish = index + "-publish"
        observed: IndexObserved = {
            "inspection": "skipped",
            "published": "",
            "publisher": "skipped",
            "upload_attempted": False,
            "verification": "skipped",
        }
        self.results.update({inspect: "skipped", publish: "skipped", index: "skipped"})
        dependencies = ["pypi-prepare"]
        condition = "!cancelled() && needs.pypi-prepare.result == 'success'"
        if index == "pypi":
            dependencies.append("testpypi")
            condition += (
                " && needs.testpypi.result == 'success'"
                " && needs.pypi-prepare.outputs.production == 'true'"
            )
        assert self.jobs[inspect]["needs"] == dependencies
        assert self.jobs[inspect]["if"] == condition
        assert (
            self.jobs[inspect]["outputs"]["published"]
            == "${{ steps.inspect.outputs.published }}"
        )
        assert self.jobs[inspect]["steps"][-1]["id"] == "inspect"
        assert self.jobs[publish]["needs"] == ["pypi-prepare", inspect]
        assert self.jobs[index]["needs"] == ["pypi-prepare", inspect, publish]
        assert "if" not in self.jobs[publish]
        assert "if" not in self.jobs[index]
        assert not any(
            self.jobs[job].get("continue-on-error", False)
            for job in (inspect, publish, index)
        )

        if (
            self.fixture["cancelled"]
            or not self.ready(inspect)
            or (index == "pypi" and not self.fixture["production"])
        ):
            return observed

        observed["inspection"], observed["published"] = self.command(
            inspect, index, "inspect", plan["inspection"], output_ok=plan["output_ok"]
        )
        if self.ready(publish):
            eligible = upload_eligible(
                inspect, self.jobs[publish]["steps"], observed["published"]
            )
            publisher = plan["publisher"]
            observed["upload_attempted"] = eligible and publisher == "success"
            if observed["upload_attempted"] and plan["upload_reply"] != "accepted":
                upload = self.jobs[publish]["steps"][-1]
                if not upload.get("continue-on-error", False):
                    publisher = "failure"
            self.results[publish] = observed["publisher"] = publisher

        if self.ready(index):
            observed["verification"], outputs = self.command(
                index, index, "verify", plan["verification"]
            )
            assert outputs == ""
        return observed


@pytest.mark.parametrize("fixture", cases())
def test_publication_jobs_match_lean(fixture: Fixture, tmp_path: Path) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    replay = WorkflowReplay(tmp_path, fixture)
    test = replay.check_index("testpypi", fixture["test"])
    live = replay.check_index("pypi", fixture["live"])
    assert {"test": test, "live": live} == fixture["expected"]
