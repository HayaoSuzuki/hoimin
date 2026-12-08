"""Candidate draft digest check for the release workflow replay."""

from __future__ import annotations

import hashlib
import json
import sys
from pathlib import Path
from typing import NotRequired, TypedDict, cast


class DraftAsset(TypedDict):
    name: str
    state: str
    digest: NotRequired[str | None]


def verified_digests(manifest_name: str, content: bytes) -> dict[str, str]:
    digests = {
        name: f"sha256:{digest}"
        for digest, name in (
            row.split("  ", 1) for row in content.decode().splitlines()
        )
    }
    return digests | {manifest_name: f"sha256:{hashlib.sha256(content).hexdigest()}"}


def draft_matches_verified_assets(
    expected: dict[str, str], pages: list[list[DraftAsset]]
) -> bool:
    checked: set[str] = set()
    for page in pages:
        for asset in page:
            name = asset["name"]
            if name not in expected:
                continue
            if (
                name in checked
                or asset["state"] != "uploaded"
                or asset.get("digest") != expected[name]
            ):
                return False
            checked.add(name)
    return checked == expected.keys()


if __name__ == "__main__":
    expected = cast("dict[str, str]", json.loads(Path(sys.argv[1]).read_text()))
    pages = cast("list[list[DraftAsset]]", json.loads(Path(sys.argv[2]).read_text()))
    if not draft_matches_verified_assets(expected, pages):
        sys.exit("Draft assets differ from the verified release files")
