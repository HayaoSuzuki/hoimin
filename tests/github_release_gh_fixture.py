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
    lookup_id: bool
    publish: str
    asset_listing_available: bool
    unverified_local_asset: bool
    publish_status_available: bool
    published_listing: str


def transfer(release: Release, job: Job, arguments: list[str]) -> bool:
    assert release["phase"] == "draft"
    tracked = Path("tracked-assets.txt").read_text().splitlines()
    verified = cast(
        "dict[str, str]", json.loads(Path("verified-digests.json").read_text())
    )
    assert arguments[-1] == "--clobber"
    expected = {str(Path("dist") / name) for name in verified}
    uploaded = set(arguments[:-1])
    assert len(arguments) == len(uploaded) + 1
    assert expected <= uploaded
    extra = uploaded - expected
    if extra:
        assert job["unverified_local_asset"]
        assert extra == {"dist/unverified.zip"}
        release["extra_asset"] = True
    observed = {
        name: "sha256:" + hashlib.sha256((Path("dist") / name).read_bytes()).hexdigest()
        for name in verified
    }
    assert all(
        observed[name] == verified[name] for name in verified.keys() - set(tracked)
    )
    for i, (asset, outcome, name) in enumerate(
        zip(release["assets"], job["upload"], tracked, strict=True)
    ):
        stored = "verified" if observed[name] == verified[name] else "changed"
        release["assets"][i] = {
            "unchanged": asset,
            "removed_then_failed": "missing",
            "left_starter": "starter",
            "stored_without_reply": stored,
            "acknowledged": stored,
        }[outcome]
    acknowledged = all(reply == "acknowledged" for reply in job["upload"])
    if acknowledged:
        rows = [
            {"name": name, "state": "uploaded", "digest": digest}
            for name, digest in observed.items()
        ]
        if release["extra_asset"]:
            rows.append({"name": "older-extra-file", "state": "uploaded", "digest": ""})
        # Put later required entries on a different page.
        Path("asset-listing.json").write_text(json.dumps([rows[:4], rows[4:]]))
    return acknowledged


def list_published_assets(release: Release, listing: str) -> bool:
    if listing == "unavailable":
        return False
    saved = Path("asset-listing.json")
    if saved.exists():
        pages = json.loads(saved.read_text())
    else:
        verified = json.loads(Path("verified-digests.json").read_text())
        tracked = Path("tracked-assets.txt").read_text().splitlines()
        assets = dict(zip(tracked, release["assets"], strict=True))
        pages = [
            [
                {
                    "name": name,
                    "state": "uploaded",
                    "digest": digest if asset == "verified" else "sha256:" + "0" * 64,
                }
                for name, digest in verified.items()
                if (asset := assets.get(name, "verified")) != "missing"
            ]
        ]
        if release["extra_asset"]:
            pages.append(
                [{"name": "older-extra-file", "state": "uploaded", "digest": ""}]
            )
    if listing == "mismatching":
        pages[0].pop()
    sys.stdout.write(json.dumps(pages))
    return True


def invoke_api(arguments: list[str], release: Release, job: Job) -> tuple[str, bool]:
    if arguments == ["--paginate", "--slurp", "repos/owner/project/releases/42/assets"]:
        if release["phase"] == "published":
            return "inspect_published_assets", list_published_assets(
                release, job["published_listing"]
            )
        assert release["phase"] == "draft"
        if job["asset_listing_available"]:
            sys.stdout.write(Path("asset-listing.json").read_text())
        return "inspect_draft_assets", job["asset_listing_available"]
    if arguments == ["repos/owner/project/releases/42", "--jq", ".draft == false"]:
        # A nonzero command may still have written a partial response.
        sys.stdout.write(json.dumps(release["phase"] == "published") + "\n")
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
            "view",
            "v1.2.3",
            "--json",
            "isDraft",
            "--jq",
            '.isDraft | select(type == "boolean")',
        ]:
            if release["phase"] == "missing":
                return "inspect", False
            sys.stdout.write(json.dumps(release["phase"] == "draft") + "\n")
            return "inspect", True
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
            return "create", job["create"] == "acknowledged"
        case ["release", "upload", "v1.2.3", *files]:
            return "upload", transfer(release, job, files)
        case [
            "release",
            "view",
            "v1.2.3",
            "--json",
            "databaseId",
            "--jq",
            ".databaseId",
        ]:
            assert release["phase"] != "missing"
            if job["lookup_id"]:
                sys.stdout.write("42\n")
            return "lookup_id", job["lookup_id"]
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
