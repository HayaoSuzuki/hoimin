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
    match data:
        case {"git_tags": tags}:
            git_tags = [TagObservation(tag) for tag in tags]
        case _:
            git_tags = None
    return {
        "plan": data["plan"],
        "observations": [DraftObservation(value) for value in data["observations"]],
        "replacement": Replacement(
            data.get("replacement", Replacement.UNCHANGED.value)
        ),
        "recovery": Replacement(data.get("recovery", Replacement.UNCHANGED.value)),
        "delete_reply": Reply(data.get("delete_reply", Reply.ACKNOWLEDGED.value)),
        "git_tags": git_tags,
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
        match case["git_tags"]:
            case None:
                return int(not emit_tag_ref())
            case observations:
                return int(not emit_tag_ref(observations[prior.count(READ_TAG)]))
    elif call == READ_ANNOTATION:
        emit_annotated_tag()
    elif call == READ_DRAFT:
        assets = observed_assets(case, prior, after_inventory=True)
        match PUBLISH in prior:
            case True:
                emit(
                    {
                        "id": 42,
                        "tag_name": "v1.2.3",
                        "draft": False,
                        "prerelease": False,
                        "assets": assets,
                    }
                )
            case False:
                return emit_draft(case["observations"][prior.count(READ_DRAFT)], assets)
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
        match upload(row["name"]) in prior, replace:
            case True, _:
                current.append(row)
            case False, True if delete(row["id"]) not in prior:
                current.append({**row, "state": AssetState.STARTER})
            case _:
                pass
    return current


def observed_assets(
    case: Scenario, prior: list[list[str]], *, after_inventory: bool
) -> list[AssetRow]:
    planned, *_ = fixture_assets()
    asset_id = planned["id"]
    delete_call = delete(asset_id)
    match delete_call in prior, case["delete_reply"], after_inventory:
        case True, Reply.REJECTED, _:
            prior = [call for call in prior if call != delete_call]
            replacement = case["recovery"]
        case True, Reply.APPLIED_WITHOUT_REPLY | Reply.ACKNOWLEDGED, _:
            replacement = case["recovery"]
        case False, _, True:
            replacement = case["replacement"]
        case False, _, False:
            replacement = Replacement.UNCHANGED
    rows = stored_assets(case["plan"], prior)
    match changed_replacement_rows(planned, replacement):
        case None:
            return rows
        case changed:
            remaining = [row for row in rows if row["id"] != asset_id]
            remaining.extend(changed)
    if upload(planned["name"]) in prior:
        remaining.append({**planned, "id": asset_id + 1000})
    return remaining


def changed_replacement_rows(
    planned: AssetRow, change: Replacement
) -> list[AssetRow] | None:
    starter: AssetRow = {**planned, "state": AssetState.STARTER}
    new_id = planned["id"] + 1000
    rows: list[AssetRow]
    match change:
        case Replacement.RENAMED:
            rows = [{**starter, "name": "retained-backup"}]
        case Replacement.VERIFIED:
            rows = [planned]
        case Replacement.VERIFIED_NEW_ID:
            rows = [{**planned, "id": new_id}]
        case Replacement.DIFFERENT_ID:
            rows = [{**starter, "id": new_id}]
        case Replacement.DUPLICATE_ID:
            rows = [starter, {**starter, "name": "duplicate"}]
        case Replacement.DUPLICATE_NAME:
            rows = [starter, {**starter, "id": new_id}]
        case Replacement.MISSING:
            rows = []
        case Replacement.UNCHANGED:
            return None
    return rows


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
