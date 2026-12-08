"""Local gh double for replaying draft publication command outcomes."""

from __future__ import annotations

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


def transfer(release: Release, job: Job, arguments: list[str]) -> bool:
    assert release["phase"] == "draft"
    assert arguments == [
        *(f"dist/asset-{i}.zip" for i in range(len(release["assets"]))),
        "--clobber",
    ]
    for i, (asset, outcome) in enumerate(
        zip(release["assets"], job["upload"], strict=True)
    ):
        assert Path(arguments[i]).read_bytes() == f"asset-{i}".encode()
        release["assets"][i] = {
            "unchanged": asset,
            "removed_then_failed": "missing",
            "left_starter": "starter",
            "stored_without_reply": "verified",
            "acknowledged": "verified",
        }[outcome]
    return all(reply == "acknowledged" for reply in job["upload"])


def invoke(arguments: list[str], release: Release, job: Job) -> tuple[str, bool]:
    match arguments:
        case ["release", "view", "v1.2.3", "--json", "isDraft"]:
            if release["phase"] == "missing":
                return "inspect", False
            sys.stdout.write(json.dumps({"isDraft": release["phase"] == "draft"}))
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
            assert release["phase"] == "draft"
            if job["lookup_id"]:
                sys.stdout.write("42\n")
            return "lookup_id", job["lookup_id"]
        case [
            "api",
            "--method",
            "PATCH",
            "repos/owner/project/releases/42",
            "-F",
            "draft=false",
            "-f",
            "make_latest=legacy",
        ]:
            assert release["phase"] == "draft"
            if job["publish"] != "rejected":
                release["phase"] = "published"
            return "publish", job["publish"] == "acknowledged"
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
