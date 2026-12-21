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
    if state is not Publication.MISSING_STATUS:
        row["draft"] = not state.published
    if state is Publication.NO_PAGES:
        sys.stdout.write("[]\n")
    elif (
        state in {Publication.INVENTORY_UNAVAILABLE, Publication.NEVER_VISIBLE}
        or (state is Publication.DELAYED and not Path("delays").exists())
        or (state is Publication.MISSING and not Path("created").exists())
    ):
        sys.stdout.write("[[]]\n")
    else:
        sys.stdout.write(json.dumps([[row]]) + "\n")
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
    retagged = state in {
        Publication.RETAGGED_BEFORE_PATCH,
        Publication.PUBLISHED_RETAGGED,
    }
    prerelease = state in {
        Publication.DRAFT_PRERELEASE,
        Publication.PUBLISHED_PRERELEASE,
    }
    (assets,) = json.loads(Path("fixture-asset-listing.json").read_text())
    if state is Publication.CHANGED_BEFORE_PATCH or (
        not draft
        and state
        in {Publication.PUBLISHED_STALE_INVENTORY, Publication.ACK_STALE_INVENTORY}
    ):
        assets[0]["digest"] = "sha256:" + "0" * 64
    row = {
        "id": RELEASE_ID,
        "tag_name": "v1.2.4" if retagged else "v1.2.3",
        "draft": draft,
        "prerelease": prerelease,
        "assets": assets,
    }
    sys.stdout.write(json.dumps(row) + "\n")


def list_assets(state: Publication) -> int:
    if state is Publication.ACK_POST_LISTING_FAILS and Path("patched").exists():
        return 1
    if (
        state.published
        or state
        in {
            Publication.RETAGGED_BEFORE_PATCH,
            Publication.DRAFT_PRERELEASE,
            Publication.CHANGED_BEFORE_PATCH,
        }
        or Path("uploaded").exists()
    ):
        sys.stdout.write(Path("fixture-asset-listing.json").read_text() + "\n")
    else:
        sys.stdout.write("[[]]\n")
    return 0


def main(args: list[str]) -> int:
    with Path("calls.jsonl").open("a") as stream:
        stream.write(json.dumps(args) + "\n")
    state = Publication(os.environ["RELEASE_TEST_STATE"])
    if args == READ_TAG:
        return int(not emit_tag_ref(TagObservation(os.environ["RELEASE_TEST_GIT_TAG"])))
    if args[-1].endswith("/releases?per_page=100"):
        return inventory(state)
    if args[:2] == ["release", "create"]:
        Path("created").touch()
    elif args[:2] == ["release", "upload"] or args[:3] == ["api", "--method", "POST"]:
        if state is Publication.UPLOAD_FAILS:
            return 1
        identity = json.loads(os.environ["RELEASE_TEST_IDENTITY"])
        destination = (
            identity.get("tag_target", RELEASE_ID)
            if args[0] == "release"
            else int(args[3].split("/releases/")[1].split("/")[0])
        )
        return store_upload(destination, identity.get("live"))
    elif args[:3] == ["api", "--method", "PATCH"]:
        Path("patched").touch()
    elif args == ["api", f"repos/owner/project/releases/{RELEASE_ID}"]:
        emit_release(state)
    elif args[:2] == ["api", "--paginate"] and args[-1].endswith("/assets"):
        return list_assets(state)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
