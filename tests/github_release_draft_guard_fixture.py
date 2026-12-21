"""Local gh double for draft-state races between individual API writes."""

from __future__ import annotations

import json
import sys
from enum import Enum
from pathlib import Path
from typing import TYPE_CHECKING, TypedDict

from github_release_gh_fixture import (
    READ_ANNOTATION,
    READ_TAG,
    AssetState,
    Reply,
    TagObservation,
    emit_annotated_tag,
    emit_tag_ref,
    encode_state,
    parse_asset,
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


class DraftObservation(Enum):
    WRONG_ID = "wrong_id"
    WRONG_TAG = "wrong_tag"
    ALREADY_PUBLISHED = "already_published"
    MALFORMED = "malformed"
    PRERELEASE = "prerelease"
    MISSING_PRERELEASE = "missing_prerelease"
    MALFORMED_PRERELEASE = "malformed_prerelease"
    EXPECTED = "expected"
    UNAVAILABLE = "unavailable"


class Replacement(Enum):
    RENAMED = "renamed"
    VERIFIED = "verified"
    VERIFIED_NEW_ID = "verified_new_id"
    DIFFERENT_ID = "different_id"
    DUPLICATE_ID = "duplicate_id"
    DUPLICATE_NAME = "duplicate_name"
    MISSING = "missing"
    UNCHANGED = "unchanged"


class Scenario(TypedDict):
    plan: list[str]
    observations: list[DraftObservation]
    replacement: Replacement
    delete_reply: Reply
    recovery: Replacement
    git_tags: list[TagObservation] | None


def read_scenario() -> Scenario:
    data = json.loads(Path("draft-guard-case.json").read_text())
    return {
        "plan": data["plan"],
        "observations": [DraftObservation(value) for value in data["observations"]],
        "replacement": Replacement(data["replacement"])
        if "replacement" in data
        else Replacement.UNCHANGED,
        "recovery": Replacement(data["recovery"])
        if "recovery" in data
        else Replacement.UNCHANGED,
        "delete_reply": Reply(data["delete_reply"])
        if "delete_reply" in data
        else Reply.ACKNOWLEDGED,
        "git_tags": [TagObservation(tag) for tag in data["git_tags"]]
        if "git_tags" in data
        else None,
    }


def emit(document: object) -> None:
    sys.stdout.write(json.dumps(document, default=encode_state) + "\n")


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


def emit_draft(observation: DraftObservation, assets: list[AssetRow]) -> int:
    row: dict[str, object] = {
        "id": 42,
        "tag_name": "v1.2.3",
        "draft": True,
        "prerelease": False,
        "assets": assets,
    }
    match observation:
        case DraftObservation.WRONG_ID:
            row["id"] = 99
        case DraftObservation.WRONG_TAG:
            row["tag_name"] = "v1.2.4"
        case DraftObservation.ALREADY_PUBLISHED:
            row["draft"] = False
        case DraftObservation.MALFORMED:
            row["draft"] = 1
        case DraftObservation.PRERELEASE:
            row["prerelease"] = True
        case DraftObservation.MISSING_PRERELEASE:
            row.pop("prerelease")
        case DraftObservation.MALFORMED_PRERELEASE:
            row["prerelease"] = 0
        case DraftObservation.EXPECTED | DraftObservation.UNAVAILABLE:
            pass
    emit(row)
    return int(observation is DraftObservation.UNAVAILABLE)


def main() -> int:
    call = sys.argv[1:]
    case = read_scenario()
    log = Path("calls.jsonl")
    prior = [json.loads(line) for line in log.read_text().splitlines()]
    with log.open("a") as stream:
        stream.write(json.dumps(call) + "\n")
    if call == INVENTORY:
        emit([[{"id": 42, "tag_name": "v1.2.3", "draft": True}]])
    elif call == READ_TAG:
        observations = case["git_tags"]
        observed = (
            TagObservation.CURRENT
            if observations is None
            else observations[prior.count(READ_TAG)]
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
        return handle_write(call, case["delete_reply"])
    return 0


def fixture_assets() -> list[AssetRow]:
    (assets,) = json.loads(Path("fixture-asset-listing.json").read_text())
    return [parse_asset(asset) for asset in assets]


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
            current.append({**row, "state": AssetState.STARTER})
    return current


def observed_assets(
    case: Scenario, prior: list[list[str]], *, after_inventory: bool
) -> list[AssetRow]:
    planned, *_ = fixture_assets()
    asset_id = planned["id"]
    delete_call = delete(asset_id)
    if delete_call in prior:
        replacement = case["recovery"]
        if case["delete_reply"] is Reply.REJECTED:
            prior = [call for call in prior if call != delete_call]
    else:
        replacement = case["replacement"] if after_inventory else Replacement.UNCHANGED
    rows = stored_assets(case["plan"], prior)
    if replacement is Replacement.UNCHANGED:
        return rows
    remaining = [row for row in rows if row["id"] != asset_id]
    remaining.extend(changed_replacement_rows(planned, replacement))
    if upload(planned["name"]) in prior:
        remaining.append({**planned, "id": asset_id + 1000})
    return remaining


def changed_replacement_rows(planned: AssetRow, change: Replacement) -> list[AssetRow]:
    starter: AssetRow = {**planned, "state": AssetState.STARTER}
    new_id = planned["id"] + 1000
    alternatives: dict[Replacement, list[AssetRow]] = {
        Replacement.RENAMED: [{**starter, "name": "retained-backup"}],
        Replacement.VERIFIED: [planned],
        Replacement.VERIFIED_NEW_ID: [{**planned, "id": new_id}],
        Replacement.DIFFERENT_ID: [{**starter, "id": new_id}],
        Replacement.DUPLICATE_ID: [starter, {**starter, "name": "duplicate"}],
        Replacement.DUPLICATE_NAME: [starter, {**starter, "id": new_id}],
        Replacement.MISSING: [],
    }
    return alternatives[change]


def handle_write(call: list[str], delete_reply: Reply) -> int:
    if call == PUBLISH:
        return 0
    for row in fixture_assets():
        if call == delete(row["id"]):
            return int(delete_reply is not Reply.ACKNOWLEDGED)
        if call == upload(row["name"]):
            return 0
    return 2


if __name__ == "__main__":
    sys.exit(main())
