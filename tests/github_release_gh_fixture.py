"""Local gh double for replaying draft publication command outcomes."""

from __future__ import annotations

import hashlib
import json
import sys
from enum import Enum
from pathlib import Path
from typing import TypedDict, cast


class ReleasePhase(Enum):
    MISSING = "missing"
    DRAFT = "draft"
    PUBLISHED = "published"


class Asset(Enum):
    MISSING = "missing"
    PREVIOUS = "previous"
    STARTER = "starter"
    VERIFIED = "verified"
    CHANGED = "changed"


class AssetState(Enum):
    STARTER = "starter"
    UPLOADED = "uploaded"


class Upload(Enum):
    UNCHANGED = "unchanged"
    REMOVED_THEN_FAILED = "removed_then_failed"
    LEFT_STARTER = "left_starter"
    STORED_WITHOUT_REPLY = "stored_without_reply"
    ACKNOWLEDGED = "acknowledged"


class Reply(Enum):
    REJECTED = "rejected"
    APPLIED_WITHOUT_REPLY = "applied_without_reply"
    ACKNOWLEDGED = "acknowledged"


class ReleaseListing(Enum):
    CURRENT = "current"
    UNAVAILABLE = "unavailable"
    MALFORMED = "malformed"
    DUPLICATE = "duplicate"


class DraftListing(Enum):
    CURRENT = "current"
    UNAVAILABLE = "unavailable"
    MALFORMED = "malformed"
    DUPLICATE_ID = "duplicate_id"
    NO_PAGES = "no_pages"


class PublishedListing(Enum):
    CURRENT = "current"
    UNAVAILABLE = "unavailable"
    MISMATCHING = "mismatching"
    DUPLICATE_ID = "duplicate_id"


class PublishedStatus(Enum):
    CURRENT = "current"
    WRONG_ID = "wrong_id"
    WRONG_TAG = "wrong_tag"
    MALFORMED = "malformed"
    STALE_DRAFT = "stale_draft"
    PRERELEASE = "prerelease"
    MISSING_PRERELEASE = "missing_prerelease"
    MALFORMED_PRERELEASE = "malformed_prerelease"


class TagObservation(Enum):
    CURRENT = "current"
    MOVED = "moved"
    INVALID = "invalid"
    ANNOTATED = "annotated"
    UNAVAILABLE = "unavailable"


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
    phase: ReleasePhase
    assets: list[Asset]
    extra_asset: bool


class Job(TypedDict):
    create: Reply
    upload: list[Upload]
    publish: Reply
    preflight_listing: DraftListing
    initial_listing: ReleaseListing
    created_listing: ReleaseListing
    asset_listing_available: bool
    unverified_local_asset: bool
    publish_status_available: bool
    published_status: PublishedStatus
    published_listing: PublishedListing
    published_assets: AssetSnapshot
    final_draft_assets: AssetSnapshot


class AssetRow(TypedDict):
    id: int
    name: str
    state: AssetState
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


def encode_state(value: object) -> str:
    if isinstance(value, Enum) and isinstance(value.value, str):
        return value.value
    raise TypeError(type(value).__name__)


def parse_asset(row: dict[str, object]) -> AssetRow:
    row["state"] = AssetState(row["state"])
    return cast("AssetRow", row)


def emit_tag_ref(observation: TagObservation = TagObservation.CURRENT) -> bool:
    if observation is TagObservation.UNAVAILABLE:
        return False
    commit = {
        TagObservation.CURRENT: RELEASE_COMMIT,
        TagObservation.MOVED: "c" * 40,
        TagObservation.INVALID: None,
        TagObservation.ANNOTATED: ANNOTATED_TAG,
    }[observation]
    kind = "tag" if observation is TagObservation.ANNOTATED else "commit"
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
        return {
            name: parse_asset(row)
            for name, row in json.loads(STORED.read_text()).items()
        }
    tracked = Path("tracked-assets.txt").read_text().splitlines()
    known = dict(zip(tracked, release["assets"], strict=True))
    return {
        name: {
            "name": name,
            "id": asset_id,
            "state": AssetState.STARTER
            if asset is Asset.STARTER
            else AssetState.UPLOADED,
            "digest": digest if asset is Asset.VERIFIED else "sha256:" + "0" * 64,
        }
        for asset_id, (name, digest) in enumerate(approved_digests().items(), 100)
        if (asset := known.get(name, Asset.VERIFIED)) is not Asset.MISSING
    }


def transfer_outcome(job: Job, name: str) -> tuple[int | None, Upload]:
    tracked = Path("tracked-assets.txt").read_text().splitlines()
    if name in tracked:
        index = tracked.index(name)
        return index, job["upload"][index]
    return None, Upload.ACKNOWLEDGED


def delete_asset(release: Release, job: Job, asset_id: int) -> bool:
    assert release["phase"] is ReleasePhase.DRAFT
    rows = stored_assets(release)
    (asset,) = (record for record in rows.values() if record["id"] == asset_id)
    name = asset["name"]
    assert not (
        asset["state"] is AssetState.UPLOADED
        and asset["digest"] == approved_digests()[name]
    )
    index, outcome = transfer_outcome(job, name)
    if outcome is Upload.UNCHANGED:
        return False
    del rows[name]
    if index is not None:
        release["assets"][index] = Asset.MISSING
    STORED.write_text(json.dumps(rows, default=encode_state))
    return True


def upload_asset(release: Release, job: Job, name: str, path: Path) -> bool:
    assert release["phase"] is ReleasePhase.DRAFT
    assert path == Path("dist") / name
    verified = approved_digests()
    expected = verified[name]
    rows = stored_assets(release)
    assert name not in rows
    index, outcome = transfer_outcome(job, name)
    if outcome in {Upload.UNCHANGED, Upload.REMOVED_THEN_FAILED}:
        return False
    digest = "sha256:" + hashlib.sha256(path.read_bytes()).hexdigest()
    asset_id = list(verified).index(name) + 100
    state = (
        AssetState.STARTER if outcome is Upload.LEFT_STARTER else AssetState.UPLOADED
    )
    rows[name] = {"id": asset_id, "name": name, "state": state, "digest": digest}
    if index is None:
        assert digest == expected
    else:
        release["assets"][index] = (
            Asset.STARTER
            if state is AssetState.STARTER
            else Asset.VERIFIED
            if digest == expected
            else Asset.CHANGED
        )
    STORED.write_text(json.dumps(rows, default=encode_state))
    return outcome is Upload.ACKNOWLEDGED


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
            {
                "id": 99,
                "name": "older-extra-file",
                "state": AssetState.UPLOADED,
                "digest": "",
            }
        )
    sys.stdout.write(json.dumps([rows[:4], rows[4:]], default=encode_state))


def list_releases(release: Release, job: Job) -> tuple[str, bool]:
    calls = Path("calls.jsonl").read_text().splitlines()
    after_create = json.dumps("create") in calls
    listing = job["created_listing"] if after_create else job["initial_listing"]
    pages: list[list[dict[str, object]]] = [
        [{"id": 99, "tag_name": "v1.2.33", "draft": False}],
        [],
    ]
    if release["phase"] is not ReleasePhase.MISSING:
        row: dict[str, object] = {
            "id": True if listing is ReleaseListing.MALFORMED else 42,
            "tag_name": "v1.2.3",
            "draft": release["phase"] is ReleasePhase.DRAFT,
        }
        pages[-1].append(row)
        if listing is ReleaseListing.DUPLICATE:
            pages[0].append({**row, "id": 43, "draft": True})
    sys.stdout.write(json.dumps(pages))
    return (
        "inspect_after_create" if after_create else "inspect"
    ), listing is not ReleaseListing.UNAVAILABLE


def emit_published_status(
    release: Release, status: PublishedStatus, snapshot: AssetSnapshot
) -> None:
    # A nonzero command may still have written an apparently usable response.
    observed: dict[str, object] = {
        "id": 99 if status is PublishedStatus.WRONG_ID else 42,
        "tag_name": "v1.2.33" if status is PublishedStatus.WRONG_TAG else "v1.2.3",
        "draft": release["phase"] is ReleasePhase.DRAFT
        or status is PublishedStatus.STALE_DRAFT,
        "prerelease": status is PublishedStatus.PRERELEASE,
    }
    if status is PublishedStatus.MALFORMED:
        observed.pop("draft")
    elif status is PublishedStatus.MISSING_PRERELEASE:
        observed.pop("prerelease")
    elif status is PublishedStatus.MALFORMED_PRERELEASE:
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
                rows[0] = {**rows[0], "state": AssetState.STARTER}
    if release["extra_asset"]:
        rows.append(
            {
                "id": 99,
                "name": "older-extra-file",
                "state": AssetState.UPLOADED,
                "digest": "",
            }
        )
    if snapshot is not AssetSnapshot.MISSING:
        record["assets"] = {} if snapshot is AssetSnapshot.MALFORMED else rows
    sys.stdout.write(json.dumps(record, default=encode_state) + "\n")


def invoke_api(arguments: list[str], release: Release, job: Job) -> tuple[str, bool]:
    if arguments == [
        "--paginate",
        "--slurp",
        "repos/owner/project/releases?per_page=100",
    ]:
        return list_releases(release, job)
    if arguments == ["--paginate", "--slurp", "repos/owner/project/releases/42/assets"]:
        if release["phase"] is ReleasePhase.PUBLISHED:
            available = job["published_listing"] is not PublishedListing.UNAVAILABLE
            emit_listing(
                release,
                mismatching=job["published_listing"] is PublishedListing.MISMATCHING,
                duplicate_id=job["published_listing"] is PublishedListing.DUPLICATE_ID,
            )
            return "inspect_published_assets", available
        assert release["phase"] is ReleasePhase.DRAFT
        calls = Path("calls.jsonl").read_text().splitlines()
        if json.dumps("upload") in calls:
            if job["asset_listing_available"]:
                emit_listing(release)
            return "inspect_draft_assets", job["asset_listing_available"]
        available = job["preflight_listing"] is not DraftListing.UNAVAILABLE
        if job["preflight_listing"] is DraftListing.NO_PAGES:
            sys.stdout.write("[]")
        elif available:
            emit_listing(
                release,
                duplicate=job["preflight_listing"] is DraftListing.MALFORMED,
                duplicate_id=job["preflight_listing"] is DraftListing.DUPLICATE_ID,
            )
        return "plan_draft_upload", available
    assert release["phase"] is ReleasePhase.DRAFT
    assert arguments == [
        "--method",
        "PATCH",
        "repos/owner/project/releases/42",
        "-F",
        "draft=false",
        "-f",
        "make_latest=legacy",
    ]
    if job["publish"] is not Reply.REJECTED:
        release["phase"] = ReleasePhase.PUBLISHED
    return "publish", job["publish"] is Reply.ACKNOWLEDGED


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
            assert release["phase"] is ReleasePhase.MISSING
            if job["create"] is not Reply.REJECTED:
                release["phase"] = ReleasePhase.DRAFT
                STORED.write_text("{}")
            return "create", job["create"] is Reply.ACKNOWLEDGED
        case ["api", "repos/owner/project/releases/42"]:
            if (
                release["phase"] is ReleasePhase.DRAFT
                and json.dumps("publish")
                not in Path("calls.jsonl").read_text().splitlines()
            ):
                emit_draft_status(release, job["final_draft_assets"])
                return "observe_draft", True
            emit_published_status(
                release, job["published_status"], job["published_assets"]
            )
            return "confirm_publication", job["publish_status_available"]
        case ["api", *parameters]:
            return invoke_api(parameters, release, job)
        case _:
            msg = f"unsupported fixture command: {arguments}"
            raise ValueError(msg)


def read_job() -> Job:
    job = json.loads(Path("job.json").read_text())
    job["upload"] = [Upload(outcome) for outcome in job["upload"]]
    job["create"] = Reply(job["create"])
    job["publish"] = Reply(job["publish"])
    job["preflight_listing"] = DraftListing(job["preflight_listing"])
    job["initial_listing"] = ReleaseListing(job["initial_listing"])
    job["created_listing"] = ReleaseListing(job["created_listing"])
    job["published_status"] = PublishedStatus(job["published_status"])
    job["published_listing"] = PublishedListing(job["published_listing"])
    job["published_assets"] = AssetSnapshot(job["published_assets"])
    job["final_draft_assets"] = AssetSnapshot(job["final_draft_assets"])
    return cast("Job", job)


def main() -> int:
    if sys.argv[1:] == READ_TAG:
        # The per-request guard replay records tag checks separately.
        return int(not emit_tag_ref())
    server = Path("server.json")
    data = json.loads(server.read_text())
    release: Release = {
        "phase": ReleasePhase(data["phase"]),
        "assets": [Asset(asset) for asset in data["assets"]],
        "extra_asset": data["extra_asset"],
    }
    call, acknowledged = invoke(sys.argv[1:], release, read_job())
    server.write_text(json.dumps({**data, **release}, default=encode_state))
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
