"""Local gh double for the release workflow's publication scenarios."""

from __future__ import annotations

import json
import os
import sys
from enum import Enum
from pathlib import Path

from github_release_gh_fixture import READ_TAG, TagObservation, emit_tag_ref

RELEASE_ID = 42


class Publication(Enum):
    MISSING = "missing"
    DRAFT = "draft"
    PUBLISHED = "published"
    DELAYED = "delayed"
    NEVER_VISIBLE = "never-visible"
    MISSING_STATUS = "missing-status"
    INVENTORY_UNAVAILABLE = "inventory-unavailable"
    NO_PAGES = "no-pages"
    UPLOAD_FAILS = "upload-fails"
    RETAGGED_BEFORE_PATCH = "retagged-before-patch"
    PUBLISHED_RETAGGED = "published-retagged"
    DRAFT_PRERELEASE = "draft-prerelease"
    PUBLISHED_PRERELEASE = "published-prerelease"
    CHANGED_BEFORE_PATCH = "changed-before-patch"
    PUBLISHED_STALE_INVENTORY = "published-stale-inventory"
    ACK_STALE_INVENTORY = "ack-stale-inventory"
    ACK_POST_LISTING_FAILS = "ack-post-listing-fails"
    UPLOAD_IDENTITY = "upload-identity"

    @property
    def published(self) -> bool:
        return self in {
            Publication.PUBLISHED,
            Publication.PUBLISHED_RETAGGED,
            Publication.PUBLISHED_PRERELEASE,
            Publication.PUBLISHED_STALE_INVENTORY,
        }


def inventory(state: Publication) -> int:
    row: dict[str, object] = {"id": RELEASE_ID, "tag_name": "v1.2.3"}
    match state:
        case Publication.NO_PAGES:
            pages = []
        case Publication.INVENTORY_UNAVAILABLE | Publication.NEVER_VISIBLE:
            pages = [[]]
        case Publication.DELAYED if not Path("delays").exists():
            pages = [[]]
        case Publication.MISSING if not Path("created").exists():
            pages = [[]]
        case Publication.MISSING_STATUS:
            pages = [[row]]
        case _:
            row["draft"] = not state.published
            pages = [[row]]
    sys.stdout.write(json.dumps(pages) + "\n")
    return int(state is Publication.INVENTORY_UNAVAILABLE)


def store_upload(destination: int, live: list[int] | None) -> int:
    if live is not None and destination not in live:
        return 1
    with Path("upload-targets.jsonl").open("a") as out:
        out.write(json.dumps(destination) + "\n")
    if destination == RELEASE_ID:
        Path("uploaded").touch()
    return 0


def emit_release(state: Publication) -> None:
    draft = not state.published and not Path("patched").exists()
    (assets,) = json.loads(Path("fixture-asset-listing.json").read_text())
    row = {
        "id": RELEASE_ID,
        "tag_name": "v1.2.3",
        "draft": draft,
        "prerelease": False,
        "assets": assets,
    }
    match state:
        case Publication.RETAGGED_BEFORE_PATCH | Publication.PUBLISHED_RETAGGED:
            row["tag_name"] = "v1.2.4"
        case Publication.DRAFT_PRERELEASE | Publication.PUBLISHED_PRERELEASE:
            row["prerelease"] = True
        case Publication.CHANGED_BEFORE_PATCH:
            assets[0]["digest"] = "sha256:" + "0" * 64
        case (
            Publication.PUBLISHED_STALE_INVENTORY | Publication.ACK_STALE_INVENTORY
        ) if not draft:
            assets[0]["digest"] = "sha256:" + "0" * 64
        case _:
            pass
    sys.stdout.write(json.dumps(row) + "\n")


def list_assets(state: Publication) -> int:
    match state:
        case Publication.ACK_POST_LISTING_FAILS if Path("patched").exists():
            return 1
        case (
            Publication.RETAGGED_BEFORE_PATCH
            | Publication.DRAFT_PRERELEASE
            | Publication.CHANGED_BEFORE_PATCH
        ):
            listing = Path("fixture-asset-listing.json").read_text()
        case _ if state.published or Path("uploaded").exists():
            listing = Path("fixture-asset-listing.json").read_text()
        case _:
            listing = "[[]]"
    sys.stdout.write(listing + "\n")
    return 0


def upload(state: Publication, args: list[str]) -> int:
    match state:
        case Publication.UPLOAD_FAILS:
            return 1
        case _:
            identity = json.loads(os.environ["RELEASE_TEST_IDENTITY"])
    match args:
        case ["release", "upload", *_]:
            destination = identity.get("tag_target", RELEASE_ID)
        case ["api", "--method", "POST", url, *_]:
            destination = int(url.split("/releases/")[1].split("/")[0])
        case _:
            raise AssertionError(args)
    return store_upload(destination, identity.get("live"))


def main(args: list[str]) -> int:
    with Path("calls.jsonl").open("a") as stream:
        stream.write(json.dumps(args) + "\n")
    state = Publication(os.environ["RELEASE_TEST_STATE"])
    match args:
        case _ if args == READ_TAG:
            return int(
                not emit_tag_ref(TagObservation(os.environ["RELEASE_TEST_GIT_TAG"]))
            )
        case [*_, endpoint] if endpoint.endswith("/releases?per_page=100"):
            return inventory(state)
        case ["release", "create", *_]:
            Path("created").touch()
        case ["release", "upload", *_] | ["api", "--method", "POST", *_]:
            return upload(state, args)
        case ["api", "--method", "PATCH", *_]:
            Path("patched").touch()
        case ["api", endpoint] if (
            endpoint == f"repos/owner/project/releases/{RELEASE_ID}"
        ):
            emit_release(state)
        case ["api", "--paginate", *_, endpoint] if endpoint.endswith("/assets"):
            return list_assets(state)
        case _:
            pass
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
