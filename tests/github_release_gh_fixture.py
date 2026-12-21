"""Local gh double for replaying draft publication command outcomes."""

from __future__ import annotations

import hashlib
import json
import sys
from enum import Enum
from pathlib import Path
from typing import TypedDict, cast


class AssetSnapshot(Enum):
    """Asset observations emitted by the publication model."""

    CURRENT = "current"
    MISMATCHING = "mismatching"
    INCOMPLETE = "incomplete"
    MISSING = "missing"
    MALFORMED = "malformed"
    DUPLICATE = "duplicate"
    STARTER = "starter"
    DUPLICATE_ID = "duplicate_id"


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
    published_assets: str
    final_draft_assets: str


class AssetRow(TypedDict):
    id: int
    name: str
    state: str
    digest: str


STORED = Path("stored-assets.json")
RELEASE_COMMIT = "a" * 40
ANNOTATED_TAG = "b" * 40
READ_TAG = ["api", "--method", "GET", "repos/owner/project/git/ref/tags/v1.2.3"]
READ_ANNOTATION = [
    "api",
    "--method",
    "GET",
    f"repos/owner/project/git/tags/{ANNOTATED_TAG}",
]


def emit_tag_ref(observation: str = "current") -> bool:
    if observation == "unavailable":
        return False
    commit = {
        "current": RELEASE_COMMIT,
        "moved": "c" * 40,
        "invalid": None,
        "annotated": ANNOTATED_TAG,
    }[observation]
    kind = "tag" if observation == "annotated" else "commit"
    sys.stdout.write(
        json.dumps({"ref": "refs/tags/v1.2.3", "object": {"type": kind, "sha": commit}})
    )
    return True


def emit_annotated_tag() -> None:
    sys.stdout.write(
        json.dumps(
            {"sha": ANNOTATED_TAG, "object": {"type": "commit", "sha": RELEASE_COMMIT}}
        )
    )


def approved_digests() -> dict[str, str]:
    return cast("dict[str, str]", json.loads(Path("verified-digests.json").read_text()))


def stored_assets(release: Release) -> dict[str, AssetRow]:
    if STORED.exists():
        return cast("dict[str, AssetRow]", json.loads(STORED.read_text()))
    tracked = Path("tracked-assets.txt").read_text().splitlines()
    known = dict(zip(tracked, release["assets"], strict=True))
    return {
        name: {
            "name": name,
            "id": asset_id,
            "state": "starter" if asset == "starter" else "uploaded",
            "digest": digest if asset == "verified" else "sha256:" + "0" * 64,
        }
        for asset_id, (name, digest) in enumerate(approved_digests().items(), 100)
        if (asset := known.get(name, "verified")) != "missing"
    }


def transfer_outcome(job: Job, name: str) -> tuple[int | None, str]:
    tracked = Path("tracked-assets.txt").read_text().splitlines()
    if name in tracked:
        index = tracked.index(name)
        return index, job["upload"][index]
    return None, "acknowledged"


def delete_asset(release: Release, job: Job, asset_id: int) -> bool:
    assert release["phase"] == "draft"
    rows = stored_assets(release)
    (asset,) = (record for record in rows.values() if record["id"] == asset_id)
    name = asset["name"]
    assert not (
        asset["state"] == "uploaded" and asset["digest"] == approved_digests()[name]
    )
    index, outcome = transfer_outcome(job, name)
    if outcome == "unchanged":
        return False
    del rows[name]
    if index is not None:
        release["assets"][index] = "missing"
    STORED.write_text(json.dumps(rows))
    return True


def upload_asset(release: Release, job: Job, name: str, path: Path) -> bool:
    assert release["phase"] == "draft"
    assert path == Path("dist") / name
    verified = approved_digests()
    expected = verified[name]
    rows = stored_assets(release)
    assert name not in rows
    index, outcome = transfer_outcome(job, name)
    if outcome in {"unchanged", "removed_then_failed"}:
        return False
    digest = "sha256:" + hashlib.sha256(path.read_bytes()).hexdigest()
    asset_id = list(verified).index(name) + 100
    state = "starter" if outcome == "left_starter" else "uploaded"
    rows[name] = {"id": asset_id, "name": name, "state": state, "digest": digest}
    if index is None:
        assert digest == expected
    else:
        release["assets"][index] = (
            "starter"
            if state == "starter"
            else "verified"
            if digest == expected
            else "changed"
        )
    STORED.write_text(json.dumps(rows))
    return outcome == "acknowledged"


def emit_listing(
    release: Release,
    *,
    mismatching: bool = False,
    duplicate: bool = False,
    duplicate_id: bool = False,
) -> None:
    rows = list(stored_assets(release).values())
    if mismatching:
        rows.pop(0)
    if duplicate:
        rows.append(rows[0])
    if duplicate_id:
        rows[-1] = {**rows[-1], "id": rows[0]["id"]}
    if release["extra_asset"]:
        rows.append(
            {"id": 99, "name": "older-extra-file", "state": "uploaded", "digest": ""}
        )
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


def emit_published_status(
    release: Release, status: str, snapshot: AssetSnapshot
) -> None:
    # A nonzero command may still have written an apparently usable response.
    observed: dict[str, object] = {
        "id": 99 if status == "wrong_id" else 42,
        "tag_name": "v1.2.33" if status == "wrong_tag" else "v1.2.3",
        "draft": release["phase"] == "draft" or status == "stale_draft",
        "prerelease": status == "prerelease",
    }
    if status == "malformed":
        observed.pop("draft")
    elif status == "missing_prerelease":
        observed.pop("prerelease")
    elif status == "malformed_prerelease":
        observed["prerelease"] = 0
    emit_release_snapshot(observed, release, snapshot)


def emit_draft_status(release: Release, snapshot: AssetSnapshot) -> None:
    record: dict[str, object] = {
        "id": 42,
        "tag_name": "v1.2.3",
        "draft": True,
        "prerelease": False,
    }
    emit_release_snapshot(record, release, snapshot)


def emit_release_snapshot(
    record: dict[str, object], release: Release, snapshot: AssetSnapshot
) -> None:
    rows = list(stored_assets(release).values())
    if rows:
        match snapshot:
            case (
                AssetSnapshot.CURRENT | AssetSnapshot.MISSING | AssetSnapshot.MALFORMED
            ):
                pass
            case AssetSnapshot.MISMATCHING:
                rows[0] = {**rows[0], "digest": "sha256:" + "0" * 64}
            case AssetSnapshot.INCOMPLETE:
                rows.pop(0)
            case AssetSnapshot.DUPLICATE:
                rows.append(rows[0])
            case AssetSnapshot.DUPLICATE_ID:
                rows[1] = {**rows[1], "id": rows[0]["id"]}
            case AssetSnapshot.STARTER:
                rows[0] = {**rows[0], "state": "starter"}
    if release["extra_asset"]:
        rows.append(
            {"id": 99, "name": "older-extra-file", "state": "uploaded", "digest": ""}
        )
    if snapshot is not AssetSnapshot.MISSING:
        record["assets"] = {} if snapshot is AssetSnapshot.MALFORMED else rows
    sys.stdout.write(json.dumps(record) + "\n")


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
            emit_listing(
                release,
                mismatching=job["published_listing"] == "mismatching",
                duplicate_id=job["published_listing"] == "duplicate_id",
            )
            return "inspect_published_assets", available
        assert release["phase"] == "draft"
        calls = Path("calls.jsonl").read_text().splitlines()
        if json.dumps("upload") in calls:
            if job["asset_listing_available"]:
                emit_listing(release)
            return "inspect_draft_assets", job["asset_listing_available"]
        available = job["preflight_listing"] != "unavailable"
        if job["preflight_listing"] == "no_pages":
            sys.stdout.write("[]")
        elif available:
            emit_listing(
                release,
                duplicate=job["preflight_listing"] == "malformed",
                duplicate_id=job["preflight_listing"] == "duplicate_id",
            )
        return "plan_draft_upload", available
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
        case ["api", "--method", "DELETE", endpoint, "--silent"]:
            prefix = "repos/owner/project/releases/assets/"
            assert endpoint.startswith(prefix)
            return "upload", delete_asset(
                release, job, int(endpoint.removeprefix(prefix))
            )
        case [
            "api",
            "--method",
            "POST",
            url,
            "--header",
            "Content-Type: application/octet-stream",
            "--input",
            path,
            "--silent",
        ]:
            prefix = "https://uploads.github.com/repos/owner/project/releases/42/assets?name="
            assert url.startswith(prefix)
            return "upload", upload_asset(
                release, job, url.removeprefix(prefix), Path(path)
            )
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
        case ["api", "repos/owner/project/releases/42"]:
            if (
                release["phase"] == "draft"
                and json.dumps("publish")
                not in Path("calls.jsonl").read_text().splitlines()
            ):
                emit_draft_status(release, AssetSnapshot(job["final_draft_assets"]))
                return "observe_draft", True
            emit_published_status(
                release, job["published_status"], AssetSnapshot(job["published_assets"])
            )
            return "confirm_publication", job["publish_status_available"]
        case ["api", *parameters]:
            return invoke_api(parameters, release, job)
        case _:
            msg = f"unsupported fixture command: {arguments}"
            raise ValueError(msg)


def main() -> int:
    if sys.argv[1:] == READ_TAG:
        # The per-request guard replay records tag checks separately.
        return int(not emit_tag_ref())
    server = Path("server.json")
    release = cast("Release", json.loads(server.read_text()))
    job = cast("Job", json.loads(Path("job.json").read_text()))
    call, acknowledged = invoke(sys.argv[1:], release, job)
    server.write_text(json.dumps(release))
    log = Path("calls.jsonl")
    # This model groups asset writes into one batch. The separate guard replay
    # checks each draft read and write in order.
    if call != "observe_draft" and (
        call != "upload" or json.dumps("upload") not in log.read_text().splitlines()
    ):
        with log.open("a") as calls:
            calls.write(json.dumps(call) + "\n")
    return 0 if acknowledged else 1


if __name__ == "__main__":
    sys.exit(main())
