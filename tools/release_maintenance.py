"""Retire merged PR caches and redundant archives of completed releases."""

from __future__ import annotations

import argparse
import json
import re
import shutil
import subprocess
import sys
import time
from collections import Counter
from datetime import UTC, datetime, timedelta
from enum import Enum
from typing import TYPE_CHECKING

from tools.ci_selection import object_mapping
from tools.release_draft import AssetState, parse_state
from tools.release_policy import (
    PLATFORM_NAMES,
    SEMVER,
    matches_wheel_inventory,
    stable_wheel_version,
)

if TYPE_CHECKING:
    from collections.abc import Callable, Mapping, Sequence

REPO = "repos/HayaoSuzuki/hoimin"
WEEK = timedelta(days=7)
# Earlier release.yml runs used the same four names without an attempt suffix.
ARCHIVE = re.compile(
    r"(?:verified-release|release-(?:"
    + "|".join(PLATFORM_NAMES)
    + r"))(?:-[1-9][0-9]*)?"
)
MERGE_REF = re.compile(r"refs/pull/([1-9][0-9]*)/merge")
MAX_DELETES = 60
type Row = Mapping[str, object]


class RunStatus(Enum):
    COMPLETED = "completed"
    QUEUED = "queued"
    IN_PROGRESS = "in_progress"


class RunConclusion(Enum):
    SUCCESS = "success"
    FAILURE = "failure"
    CANCELLED = "cancelled"


class PullRequestState(Enum):
    OPEN = "open"
    CLOSED = "closed"


def identifier(value: object) -> int:
    if type(value) is not int or value <= 0:
        msg = "Expected a positive GitHub ID"
        raise ValueError(msg)
    return value


def cache_ids(caches: Sequence[Row], merged: Callable[[int], bool]) -> set[int]:
    """Branch names are never sufficient evidence of a merge."""
    decisions: dict[int, bool] = {}
    result = set()
    for cache in caches:
        if match := MERGE_REF.fullmatch(str(cache["ref"])):
            number = int(match[1])
            if number not in decisions:
                decisions[number] = merged(number)
            if decisions[number]:
                result.add(identifier(cache["id"]))
    return result


def complete_release(row: Row, tag: str, now: datetime) -> bool:
    published = row.get("published_at")
    if (
        row.get("draft") is not False
        or row.get("prerelease") is not False
        or not isinstance(published, str)
    ):
        return False
    if datetime.fromisoformat(published) + WEEK > now:
        return False
    expected = {"SHA256SUMS"}
    for platform in PLATFORM_NAMES:
        prefix = f"hoimin-{tag}-{platform}"
        expected.add(prefix + (".zip" if platform.startswith("windows") else ".tar.gz"))
        expected.update(
            prefix + f"-{kind}.cdx.json" for kind in ("standalone", "wheel")
        )
    assets = row["assets"]
    if not isinstance(assets, list):
        return False
    uploaded = [
        str(asset["name"])
        for item in assets
        if parse_state(AssetState, (asset := object_mapping(item))["state"])
        is AssetState.UPLOADED
        and re.fullmatch(r"sha256:[0-9a-f]{64}", str(asset.get("digest")))
    ]
    names = set(uploaded)
    return (
        len(assets) == len(names)
        and expected <= names
        and matches_wheel_inventory(stable_wheel_version(tag), names - expected)
    )


def released_commits(
    tags: Sequence[Row], releases: Sequence[Row], now: datetime
) -> set[str]:
    """Skip ambiguous tag or release inventories, including a second draft."""
    counts = Counter(str(row["tag_name"]) for row in releases)
    commits: dict[str, str] = {}
    for row in tags:
        tag = str(row["name"])
        if tag in commits:
            msg = "Duplicate release tag"
            raise ValueError(msg)
        if re.fullmatch("v" + SEMVER, tag):
            commits[tag] = str(object_mapping(row["commit"])["sha"])
    uses = Counter(commits.values())
    return {
        sha
        for row in releases
        if counts[tag := str(row["tag_name"])] == 1
        and (sha := commits.get(tag)) is not None
        and re.fullmatch("[0-9a-f]{40}", sha)
        and uses[sha] == 1
        and complete_release(row, tag, now)
    }


def archive_ids(
    tags: Sequence[Row],
    releases: Sequence[Row],
    runs: Sequence[Row],
    artifacts: Sequence[Row],
    now: datetime,
) -> set[int]:
    """Require the successful release run and the artifact to agree on the commit."""
    published = released_commits(tags, releases, now)
    eligible = {
        (identifier(run["id"]), str(run["head_sha"]))
        for run in runs
        if run["event"] == "push"
        and run["head_branch"] == "main"
        and run["path"] == ".github/workflows/release.yml"
        and parse_state(RunStatus, run["status"]) is RunStatus.COMPLETED
        and parse_state(RunConclusion, run["conclusion"]) is RunConclusion.SUCCESS
        and str(run["head_sha"]) in published
    }
    result = set()
    for item in artifacts:
        if item["expired"] is not False or not ARCHIVE.fullmatch(str(item["name"])):
            continue
        source = object_mapping(item["workflow_run"])
        if (identifier(source["id"]), str(source["head_sha"])) in eligible:
            result.add(identifier(item["id"]))
    return result


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apply", action="store_true", help="delete the selected IDs")
    parser.add_argument(
        "--caches-only", action="store_true", help="skip all release archives"
    )
    args = parser.parse_args()
    gh = shutil.which("gh")
    if gh is None:
        msg = "Install gh before running release maintenance"
        raise RuntimeError(msg)

    def api(path: str, *flags: str) -> bytes:
        return subprocess.run(  # noqa: S603 -- resolved gh, fixed repo and integer IDs
            [gh, "api", f"{REPO}/{path}", *flags],
            stdout=subprocess.PIPE,
            check=True,
            timeout=360,
        ).stdout

    def rows(endpoint: str, key: str | None = None) -> list[Row]:
        separator = "&" if "?" in endpoint else "?"
        pages = json.loads(
            api(endpoint + separator + "per_page=100", "--paginate", "--slurp")
        )
        return [
            object_mapping(item)
            for page in pages
            for item in (page[key] if key is not None else page)
        ]

    def merged(number: int) -> bool:
        pr = object_mapping(json.loads(api(f"pulls/{number}")))
        return (
            pr["number"] == number
            and pr["merged"] is True
            and parse_state(PullRequestState, pr["state"]) is PullRequestState.CLOSED
        )

    def retire(resource: str, ids: set[int]) -> None:
        # Finish pagination before removing IDs. Bound writes during backlog cleanup.
        sys.stdout.write(f"{resource} eligible={len(ids)}\n")
        for item in sorted(ids)[:MAX_DELETES]:
            path = f"actions/{resource}/{item}"
            if args.apply:
                api(path, "--method", "DELETE")
                time.sleep(1)
            sys.stdout.write(f"{'deleted' if args.apply else 'would delete'} {path}\n")

    retire("caches", cache_ids(rows("actions/caches", "actions_caches"), merged))
    if args.caches_only:
        return
    artifacts = rows("actions/artifacts", "artifacts")
    archives = archive_ids(
        rows("tags"),
        rows("releases"),
        rows(
            "actions/workflows/release.yml/runs?branch=main&event=push&status=success",
            "workflow_runs",
        ),
        artifacts,
        datetime.now(UTC),
    )
    retire("artifacts", archives)


if __name__ == "__main__":
    main()
