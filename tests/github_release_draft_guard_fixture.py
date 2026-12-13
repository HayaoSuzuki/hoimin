"""Local gh double for draft-state races between individual API writes."""

from __future__ import annotations

import json
import sys
from pathlib import Path
from typing import TYPE_CHECKING, NotRequired, TypedDict, cast

from github_release_gh_fixture import (
    READ_ANNOTATION,
    READ_TAG,
    emit_annotated_tag,
    emit_tag_ref,
)

if TYPE_CHECKING:
    from github_release_gh_fixture import AssetRow

RELEASE = "repos/owner/project/releases/42"
READ_DRAFT = ["api", RELEASE]
INVENTORY = [
    "api",
    "--paginate",
    "--slurp",
    "repos/owner/project/releases?per_page=100",
]
ASSETS = ["api", "--paginate", "--slurp", f"{RELEASE}/assets"]
PUBLISH = [
    "api",
    "--method",
    "PATCH",
    RELEASE,
    "-F",
    "draft=false",
    "-f",
    "make_latest=legacy",
]


class Scenario(TypedDict):
    plan: list[str]
    observations: list[str]
    replacement: NotRequired[str]
    delete_reply: NotRequired[str]
    recovery: NotRequired[str]
    git_tags: NotRequired[list[str]]


def emit(document: object) -> None:
    sys.stdout.write(json.dumps(document) + "\n")


def upload(name: str) -> list[str]:
    return [
        "api",
        "--method",
        "POST",
        f"https://uploads.github.com/{RELEASE}/assets?name={name}",
        "--header",
        "Content-Type: application/octet-stream",
        "--input",
        f"dist/{name}",
        "--silent",
    ]


def delete(asset_id: int) -> list[str]:
    return [
        "api",
        "--method",
        "DELETE",
        f"repos/owner/project/releases/assets/{asset_id}",
        "--silent",
    ]


def emit_draft(observation: str, assets: list[AssetRow]) -> int:
    row: dict[str, object] = {
        "id": 42,
        "tag_name": "v1.2.3",
        "draft": True,
        "prerelease": False,
        "assets": assets,
    }
    match observation:
        case "wrong_id":
            row["id"] = 99
        case "wrong_tag":
            row["tag_name"] = "v1.2.4"
        case "already_published":
            row["draft"] = False
        case "malformed":
            row["draft"] = 1
        case "prerelease":
            row["prerelease"] = True
        case "missing_prerelease":
            row.pop("prerelease")
        case "malformed_prerelease":
            row["prerelease"] = 0
        case "expected" | "unavailable":
            pass
        case _:
            return 2
    emit(row)
    return int(observation == "unavailable")


def main() -> int:
    call = sys.argv[1:]
    case = cast("Scenario", json.loads(Path("draft-guard-case.json").read_text()))
    log = Path("calls.jsonl")
    prior = [json.loads(line) for line in log.read_text().splitlines()]
    with log.open("a") as stream:
        stream.write(json.dumps(call) + "\n")
    if call == INVENTORY:
        emit([[{"id": 42, "tag_name": "v1.2.3", "draft": True}]])
    elif call == READ_TAG:
        observations = case.get("git_tags")
        observed = (
            "current" if observations is None else observations[prior.count(READ_TAG)]
        )
        return int(not emit_tag_ref(observed))
    elif call == READ_ANNOTATION:
        emit_annotated_tag()
    elif call == READ_DRAFT:
        if PUBLISH in prior:
            emit(
                {
                    "id": 42,
                    "tag_name": "v1.2.3",
                    "draft": False,
                    "prerelease": False,
                    "assets": observed_assets(case, prior, after_inventory=True),
                }
            )
        else:
            return emit_draft(
                case["observations"][prior.count(READ_DRAFT)],
                observed_assets(case, prior, after_inventory=True),
            )
    elif call == ASSETS:
        emit([observed_assets(case, prior, after_inventory=READ_DRAFT in prior)])
    else:
        return handle_write(call, case.get("delete_reply"))
    return 0


def fixture_assets() -> list[AssetRow]:
    (assets,) = cast(
        "list[list[AssetRow]]",
        json.loads(Path("fixture-asset-listing.json").read_text()),
    )
    return assets


def stored_assets(plan: list[str], prior: list[list[str]]) -> list[AssetRow]:
    original = fixture_assets()
    replacements = [
        index > 0 and plan[index - 1] == "DELETE"
        for index, method in enumerate(plan)
        if method == "POST"
    ]
    current = original[len(replacements) :]
    for row, replace in zip(original, replacements, strict=False):
        if upload(row["name"]) in prior:
            current.append(row)
        elif replace and delete(row["id"]) not in prior:
            current.append({**row, "state": "starter"})
    return current


def observed_assets(
    case: Scenario, prior: list[list[str]], *, after_inventory: bool
) -> list[AssetRow]:
    planned, *_ = fixture_assets()
    asset_id = planned["id"]
    delete_call = delete(asset_id)
    if delete_call in prior:
        change = case.get("recovery")
        if case.get("delete_reply") == "rejected":
            prior = [call for call in prior if call != delete_call]
    else:
        change = case.get("replacement") if after_inventory else None
    rows = stored_assets(case["plan"], prior)
    if change in (None, "unchanged"):
        return rows
    remaining = [row for row in rows if row["id"] != asset_id]
    remaining.extend(changed_replacement_rows(planned, change))
    if upload(planned["name"]) in prior:
        remaining.append({**planned, "id": asset_id + 1000})
    return remaining


def changed_replacement_rows(planned: AssetRow, change: str) -> list[AssetRow]:
    starter: AssetRow = {**planned, "state": "starter"}
    new_id = planned["id"] + 1000
    alternatives: dict[str, list[AssetRow]] = {
        "renamed": [{**starter, "name": "retained-backup"}],
        "verified": [planned],
        "verified_new_id": [{**planned, "id": new_id}],
        "different_id": [{**starter, "id": new_id}],
        "duplicate_id": [starter, {**starter, "name": "duplicate"}],
        "duplicate_name": [starter, {**starter, "id": new_id}],
        "missing": [],
    }
    return alternatives[change]


def handle_write(call: list[str], delete_reply: str | None) -> int:
    if call == PUBLISH:
        return 0
    for row in fixture_assets():
        if call == delete(row["id"]):
            return int(delete_reply in ("applied_without_reply", "rejected"))
        if call == upload(row["name"]):
            return 0
    return 2


if __name__ == "__main__":
    sys.exit(main())
