from __future__ import annotations

import json
import subprocess
import sys
from datetime import UTC, datetime
from pathlib import Path

import pytest
import yaml

from tools import release_maintenance as maintenance

ROOT = Path(__file__).resolve().parents[1]
TAG = "v1.2.3"
SHA = "b" * 40
TAGS = [{"name": TAG, "commit": {"sha": SHA}}]
RUN = {
    "id": 19,
    "event": "push",
    "head_branch": "main",
    "path": ".github/workflows/release.yml",
    "status": "completed",
    "conclusion": "success",
    "head_sha": SHA,
}
ARTIFACT = {
    "id": 91,
    "name": "verified-release-2",
    "expired": False,
    "workflow_run": {"id": 19, "head_sha": SHA},
}


def timestamp(t: int) -> str:
    return datetime.fromtimestamp(t, UTC).isoformat()


def release(
    t: int | None = 1,
    *,
    asset_state: object = "uploaded",
    linux_tag: str = "manylinux_2_17_x86_64.manylinux2014_x86_64",
) -> dict[str, object]:
    names = [
        "SHA256SUMS",
        "hoimin-1.2.3-py3-none-macosx_11_0_arm64.whl",
        "hoimin-1.2.3-py3-none-win_amd64.whl",
        f"hoimin-1.2.3-py3-none-{linux_tag}.whl",
    ]
    for platform in ("windows-x86_64", "linux-x86_64", "macos-aarch64"):
        base = f"hoimin-{TAG}-{platform}"
        names.extend(
            [
                base + (".zip" if platform.startswith("win") else ".tar.gz"),
                base + "-standalone.cdx.json",
                base + "-wheel.cdx.json",
            ]
        )
    return {
        "tag_name": TAG,
        "draft": t is None,
        "prerelease": False,
        "published_at": timestamp(t) if t is not None else None,
        "assets": [
            {"name": name, "state": asset_state, "digest": "sha256:" + "f" * 64}
            for name in names
        ],
    }


def test_maintenance_matches_lean() -> None:
    cases = (
        (ROOT / "formal/HoiminOracle/corpus/release-maintenance.jsonl")
        .read_text()
        .splitlines()
    )
    assert len(set(cases)) == 32
    for line in cases:
        case = json.loads(line)
        assert case["mode"] == "internal-fixture"
        run = RUN if case["successful"] else {**RUN, "conclusion": "failure"}
        tags = (
            TAGS if case["matching"] else [{"name": TAG, "commit": {"sha": "c" * 40}}]
        )
        artifact = (
            ARTIFACT
            if case["intermediate"]
            else {**ARTIFACT, "name": "provenance-evidence-1"}
        )
        actual = maintenance.archive_ids(
            tags,
            [release(case["published"])],
            [run],
            [artifact],
            datetime.fromtimestamp(case["now"], UTC),
        )
        assert actual == ({91} if case["delete"] else set()), line


def test_only_complete_public_main_releases_authorize_deletion() -> None:
    now = datetime.fromtimestamp(900000, UTC)
    for state in ("starter", "unknown", None, ["uploaded"]):
        assert not maintenance.archive_ids(
            TAGS, [release(asset_state=state)], [RUN], [ARTIFACT], now
        )
    for extra in (
        {"prerelease": True},
        {"draft": True},
        {"assets": []},
        {"published_at": None},
    ):
        assert not maintenance.archive_ids(
            TAGS, [{**release(), **extra}], [RUN], [ARTIFACT], now
        )
    for extra in (
        {"head_branch": "other"},
        {"event": "pull_request"},
        {"status": "queued"},
        {"status": "unknown"},
        {"conclusion": "unknown"},
        {"conclusion": None},
        {"path": "different.yml"},
        {"id": 20},
        {"head_sha": "c" * 40},
    ):
        assert not maintenance.archive_ids(
            TAGS, [release()], [{**RUN, **extra}], [ARTIFACT], now
        )
    for extra in (
        {"expired": True},
        {"workflow_run": {"id": 19, "head_sha": "a" * 40}},
        {"name": "verified-release-1.zip"},
        {"name": "smoke-wheel-linux-1"},
        {"name": "pypi-wheels-19-2-" + SHA},
        {"name": "release-unknown-1"},
    ):
        assert not maintenance.archive_ids(
            TAGS, [release()], [RUN], [{**ARTIFACT, **extra}], now
        )
    assert not maintenance.archive_ids(
        TAGS, [release(), release(None)], [RUN], [ARTIFACT], now
    )


@pytest.mark.parametrize(
    "platform", ["linux-x86_64", "windows-x86_64", "macos-aarch64"]
)
def test_platform_archives_and_preview_retention(platform: str) -> None:
    name = "release-" + platform + "-1"
    assert maintenance.archive_ids(
        TAGS,
        [release()],
        [RUN],
        [{**ARTIFACT, "name": name}],
        datetime.fromtimestamp(900000, UTC),
    ) == {91}
    workflow = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())
    uploads = {
        step["with"]["name"]: step["with"]
        for job in workflow["jobs"].values()
        for step in job.get("steps", [])
        if "actions/upload-artifact@" in step.get("uses", "")
    }
    for prefix in ("release-" + platform, "verified-release"):
        assert (
            uploads[prefix + "-${{ github.run_attempt }}"]["retention-days"]
            == "${{ github.event_name != 'push' && 7 || 0 }}"
        )
    assert (
        "retention-days" not in uploads["provenance-evidence-${{ github.run_attempt }}"]
    )


def test_only_merged_pr_refs_are_retired() -> None:
    refs = [
        "refs/heads/main",
        "refs/pull/1/merge",
        "refs/pull/2/merge",
        "refs/pull/3/merge",
        "refs/pull/1/head",
        "refs/pull/1/merge/extra",
        "refs/pull/1/merge",
    ]
    rows = [{"ref": ref, "id": i} for i, ref in enumerate(refs, 1)]
    calls = []

    def merged(number: int) -> bool:
        calls.append(number)
        return number == 1

    assert maintenance.cache_ids(rows, merged) == {2, 7}
    assert sorted(calls) == [1, 2, 3]


@pytest.mark.parametrize("apply", [False, True])
def test_paginated_inventory_limits_writes_to_confirmed_ids(
    monkeypatch: pytest.MonkeyPatch, *, apply: bool
) -> None:
    inventories = {
        "actions/caches": [
            {"actions_caches": [{"id": 1, "ref": "refs/heads/main"}]},
            {"actions_caches": [{"id": 7, "ref": "refs/pull/3/merge"}]},
        ],
        "pulls/3": {"number": 3, "merged": True, "state": "closed"},
        "tags": [TAGS],
        "releases": [[], [release()]],
        "actions/workflows/release.yml/runs": [{"workflow_runs": [RUN]}],
        "actions/artifacts": [
            {"artifacts": []},
            {
                "artifacts": [
                    ARTIFACT,
                    {**ARTIFACT, "id": 92, "name": "release-linux-x86_64"},
                    {**ARTIFACT, "id": 93, "name": "provenance-evidence-1"},
                ]
            },
        ],
    }
    writes: list[str] = []

    def run(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[bytes]:
        assert cmd[:2] == ["gh", "api"]
        path = cmd[2].removeprefix("repos/HayaoSuzuki/hoimin/").split("?")[0]
        if cmd[3:] == ["--method", "DELETE"]:
            writes.append(path)
            return subprocess.CompletedProcess(cmd, 0, b"")
        if path != "pulls/3":
            assert cmd[3:] == ["--paginate", "--slurp"]
        return subprocess.CompletedProcess(
            cmd, 0, json.dumps(inventories[path]).encode()
        )

    monkeypatch.setattr(maintenance.shutil, "which", lambda _: "gh")
    monkeypatch.setattr(maintenance.subprocess, "run", run)
    monkeypatch.setattr(maintenance.time, "sleep", lambda _: None)
    monkeypatch.setattr(
        sys, "argv", ["maintenance", "--apply"] if apply else ["maintenance"]
    )
    maintenance.main()
    assert writes == (
        ["actions/caches/7", "actions/artifacts/91", "actions/artifacts/92"]
        if apply
        else []
    )
    del inventories["actions/artifacts"]
    writes.clear()
    monkeypatch.setattr(sys, "argv", [*sys.argv, "--caches-only"])
    maintenance.main()
    assert writes == (["actions/caches/7"] if apply else [])


def test_only_trusted_schedule_can_delete_archives() -> None:
    workflow = yaml.safe_load(
        (ROOT / ".github/workflows/release-maintenance.yml").read_text()
    )
    assert set(workflow[True]) == {"schedule", "workflow_dispatch", "push"}
    assert workflow[True]["push"] == {"branches": ["main"]}
    assert workflow["permissions"] == {}
    job = workflow["jobs"]["cleanup"]
    assert job["permissions"] == {
        "actions": "write",
        "pull-requests": "read",
        "contents": "read",
    }
    assert "github.ref == 'refs/heads/main'" in job["if"]
    assert "github.repository == 'HayaoSuzuki/hoimin'" in job["if"]
    script = job["steps"][-1]["run"]
    assert "push) args=(--apply --caches-only)" in script
    assert "schedule) args=(--apply)" in script
    assert "workflow_dispatch) args=()" in script


def test_archive_retention_accepts_one_linux_spelling_after_a_week() -> None:
    first = "manylinux_2_17_x86_64.manylinux2014_x86_64"
    second = "manylinux2014_x86_64.manylinux_2_17_x86_64"
    published = release(linux_tag=second)
    cutoff = datetime.fromtimestamp(1, UTC) + maintenance.WEEK
    assert not maintenance.complete_release(
        published, TAG, datetime.fromtimestamp(2, UTC)
    )
    assert maintenance.complete_release(published, TAG, cutoff)
    assets = published["assets"]
    assert isinstance(assets, list)
    duplicate = {
        "name": f"hoimin-1.2.3-py3-none-{first}.whl",
        "state": "uploaded",
        "digest": "sha256:" + "f" * 64,
    }
    published["assets"] = [*assets, duplicate]
    assert not maintenance.complete_release(published, TAG, cutoff)
