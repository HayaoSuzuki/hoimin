"""Local gh double for replaying draft publication command outcomes."""

from __future__ import annotations

import hashlib
import json
import sys
from pathlib import Path
from typing import TypedDict, cast


class Release(TypedDict):
    phase: str
    assets: list[str]
    extra_asset: bool


class Job(TypedDict):
    create: str
    upload: list[str]
    publish: str
    preflight_listing: str
    initial_listing: str
    created_listing: str
    asset_listing_available: bool
    unverified_local_asset: bool
    publish_status_available: bool
    published_status: str
    published_listing: str


STORED = Path("stored-assets.json")


def approved_digests() -> dict[str, str]:
    return cast("dict[str, str]", json.loads(Path("verified-digests.json").read_text()))


def stored_assets(release: Release) -> dict[str, dict[str, str]]:
    if STORED.exists():
        return cast("dict[str, dict[str, str]]", json.loads(STORED.read_text()))
    tracked = Path("tracked-assets.txt").read_text().splitlines()
    known = dict(zip(tracked, release["assets"], strict=True))
    return {
        name: {
            "name": name,
            "state": "starter" if asset == "starter" else "uploaded",
            "digest": digest if asset == "verified" else "sha256:" + "0" * 64,
        }
        for name, digest in approved_digests().items()
        if (asset := known.get(name, "verified")) != "missing"
    }


def transfer(release: Release, job: Job, arguments: list[str]) -> bool:
    assert release["phase"] == "draft"
    tracked = Path("tracked-assets.txt").read_text().splitlines()
    verified = approved_digests()
    rows = stored_assets(release)
    assert arguments[-1] == "--clobber"
    expected = {
        str(Path("dist") / name)
        for name, digest in verified.items()
        if rows.get(name) != {"name": name, "state": "uploaded", "digest": digest}
    }
    uploaded = set(arguments[:-1])
    assert uploaded == expected
    assert expected
    assert len(arguments) == len(expected) + 1
    observed = {
        name: "sha256:" + hashlib.sha256((Path("dist") / name).read_bytes()).hexdigest()
        for name in verified
        if str(Path("dist") / name) in uploaded
    }
    for name in observed.keys() - set(tracked):
        assert observed[name] == verified[name]
        rows[name] = {"name": name, "state": "uploaded", "digest": observed[name]}
    acknowledged = True
    for i, (asset, outcome, name) in enumerate(
        zip(release["assets"], job["upload"], tracked, strict=True)
    ):
        if name not in observed:
            continue
        acknowledged = acknowledged and outcome == "acknowledged"
        stored = "verified" if observed[name] == verified[name] else "changed"
        release["assets"][i] = {
            "unchanged": asset,
            "removed_then_failed": "missing",
            "left_starter": "starter",
            "stored_without_reply": stored,
            "acknowledged": stored,
        }[outcome]
        if outcome == "removed_then_failed":
            rows.pop(name, None)
        elif outcome == "left_starter":
            rows[name] = {"name": name, "state": "starter"}
        elif outcome in {"stored_without_reply", "acknowledged"}:
            rows[name] = {"name": name, "state": "uploaded", "digest": observed[name]}
    STORED.write_text(json.dumps(rows))
    return acknowledged


def emit_listing(
    release: Release, *, mismatching: bool = False, duplicate: bool = False
) -> None:
    rows = list(stored_assets(release).values())
    if mismatching:
        rows.pop(0)
    if duplicate:
        rows.append(rows[0])
    if release["extra_asset"]:
        rows.append({"name": "older-extra-file", "state": "uploaded", "digest": ""})
    sys.stdout.write(json.dumps([rows[:4], rows[4:]]))


def list_releases(release: Release, job: Job) -> tuple[str, bool]:
    calls = Path("calls.jsonl").read_text().splitlines()
    after_create = json.dumps("create") in calls
    listing = job["created_listing"] if after_create else job["initial_listing"]
    pages: list[list[dict[str, object]]] = [
        [{"id": 99, "tag_name": "v1.2.33", "draft": False}],
        [],
    ]
    if release["phase"] != "missing":
        row: dict[str, object] = {
            "id": True if listing == "malformed" else 42,
            "tag_name": "v1.2.3",
            "draft": release["phase"] == "draft",
        }
        pages[-1].append(row)
        if listing == "duplicate":
            pages[0].append({**row, "id": 43, "draft": True})
    sys.stdout.write(json.dumps(pages))
    return (
        "inspect_after_create" if after_create else "inspect"
    ), listing != "unavailable"


def emit_published_status(release: Release, status: str) -> None:
    # A nonzero command may still have written an apparently usable response.
    observed = {
        "id": 99 if status == "wrong_id" else 42,
        "tag_name": "v1.2.33" if status == "wrong_tag" else "v1.2.3",
        "draft": release["phase"] == "draft" or status == "stale_draft",
    }
    if status == "malformed":
        observed.pop("draft")
    sys.stdout.write(json.dumps(observed) + "\n")


def invoke_api(arguments: list[str], release: Release, job: Job) -> tuple[str, bool]:
    if arguments == [
        "--paginate",
        "--slurp",
        "repos/owner/project/releases?per_page=100",
    ]:
        return list_releases(release, job)
    if arguments == ["--paginate", "--slurp", "repos/owner/project/releases/42/assets"]:
        if release["phase"] == "published":
            available = job["published_listing"] != "unavailable"
            emit_listing(release, mismatching=job["published_listing"] == "mismatching")
            return "inspect_published_assets", available
        assert release["phase"] == "draft"
        calls = Path("calls.jsonl").read_text().splitlines()
        if json.dumps("upload") in calls:
            if job["asset_listing_available"]:
                emit_listing(release)
            return "inspect_draft_assets", job["asset_listing_available"]
        available = job["preflight_listing"] != "unavailable"
        if available:
            emit_listing(release, duplicate=job["preflight_listing"] == "malformed")
        return "plan_draft_upload", available
    if arguments == ["repos/owner/project/releases/42"]:
        emit_published_status(release, job["published_status"])
        return "confirm_publication", job["publish_status_available"]
    assert release["phase"] == "draft"
    assert arguments == [
        "--method",
        "PATCH",
        "repos/owner/project/releases/42",
        "-F",
        "draft=false",
        "-f",
        "make_latest=legacy",
    ]
    if job["publish"] != "rejected":
        release["phase"] = "published"
    return "publish", job["publish"] == "acknowledged"


def invoke(arguments: list[str], release: Release, job: Job) -> tuple[str, bool]:
    match arguments:
        case [
            "release",
            "create",
            "v1.2.3",
            "--verify-tag",
            "--draft",
            "--title",
            "hoimin v1.2.3",
            "--generate-notes",
        ]:
            assert release["phase"] == "missing"
            if job["create"] != "rejected":
                release["phase"] = "draft"
                STORED.write_text("{}")
            return "create", job["create"] == "acknowledged"
        case ["release", "upload", "v1.2.3", *files]:
            return "upload", transfer(release, job, files)
        case ["api", *parameters]:
            return invoke_api(parameters, release, job)
        case _:
            msg = f"unsupported fixture command: {arguments}"
            raise ValueError(msg)


def main() -> int:
    server = Path("server.json")
    release = cast("Release", json.loads(server.read_text()))
    job = cast("Job", json.loads(Path("job.json").read_text()))
    call, acknowledged = invoke(sys.argv[1:], release, job)
    server.write_text(json.dumps(release))
    with Path("calls.jsonl").open("a") as calls:
        calls.write(json.dumps(call) + "\n")
    return 0 if acknowledged else 1


if __name__ == "__main__":
    sys.exit(main())
