"""Verify the required assets of a GitHub Release."""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
from collections.abc import Iterator
from pathlib import Path
from typing import cast

MANIFEST = "SHA256SUMS"
ROW = re.compile(r"([0-9a-f]{64})  ([A-Za-z0-9_.-]+)")


def verified_digests(content: bytes) -> dict[str, str]:
    if not content.endswith(b"\n"):
        msg = "Missing verified release checksums"
        raise ValueError(msg)
    digests: dict[str, str] = {
        MANIFEST: f"sha256:{hashlib.sha256(content).hexdigest()}"
    }
    for row in content.decode("utf-8").splitlines():
        match = ROW.fullmatch(row)
        if match is None or match[2] in digests:
            msg = "Malformed verified release checksums"
            raise ValueError(msg)
        digests[match[2]] = f"sha256:{match[1]}"
    return digests


def listing_rows(pages: object) -> Iterator[dict[str, object]]:
    msg = "Malformed paginated release listing"
    if not isinstance(pages, list):
        raise TypeError(msg)
    for page in pages:
        if not isinstance(page, list):
            raise TypeError(msg)
        for row in page:
            if not isinstance(row, dict):
                raise TypeError(msg)
            yield cast("dict[str, object]", row)


def find_release(tag: str, pages: object) -> tuple[int, bool] | None:
    if pages == []:
        msg = "Release inventory has no pages"
        raise ValueError(msg)
    selected = None
    for row in listing_rows(pages):
        name = row.get("tag_name")
        if not isinstance(name, str):
            msg = "Missing tag in release listing"
            raise TypeError(msg)
        if name != tag:
            continue
        if selected is not None:
            msg = f"Multiple releases use tag {tag}"
            raise ValueError(msg)
        release_id, draft = row.get("id"), row.get("draft")
        if (
            type(release_id) is not int
            or release_id <= 0
            or not isinstance(draft, bool)
        ):
            msg = f"Invalid release ID or draft status for {tag}"
            raise ValueError(msg)
        selected = (release_id, draft)
    return selected


def is_expected_published_release(document: object, release_id: str, tag: str) -> bool:
    if not isinstance(document, dict):
        return False
    observed_id = document.get("id")
    return (
        type(observed_id) is int
        and str(observed_id) == release_id
        and document.get("tag_name") == tag
        and document.get("draft") is False
    )


def matching_asset_names(expected: dict[str, str], pages: object) -> set[str] | None:
    seen: set[str] = set()
    matching: set[str] = set()
    try:
        for asset in listing_rows(pages):
            name = asset.get("name")
            if not isinstance(name, str):
                return None
            if name not in expected:
                continue
            state = asset.get("state")
            if name in seen or state not in ("uploaded", "starter"):
                return None
            seen.add(name)
            if state == "uploaded" and asset.get("digest") == expected[name]:
                matching.add(name)
    except TypeError:
        return None
    return matching


def release_matches_verified_assets(expected: dict[str, str], pages: object) -> bool:
    return matching_asset_names(expected, pages) == expected.keys()


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input_file", type=Path)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--find-release", metavar="TAG")
    action.add_argument("--verify-published", nargs=2, metavar=("ID", "TAG"))
    action.add_argument("--list-names", action="store_true")
    action.add_argument("--list-pending", type=Path)
    action.add_argument("--listing", type=Path)
    args = parser.parse_args()
    content = args.input_file.read_bytes()
    if args.find_release is not None:
        try:
            release = find_release(args.find_release, json.loads(content))
        except (TypeError, ValueError) as error:
            sys.exit(str(error))
        state = (
            "missing" if release is None else f"{release[0]} {json.dumps(release[1])}"
        )
        sys.stdout.write(state + "\n")
        return
    if args.verify_published is not None:
        release_id, tag = args.verify_published
        try:
            document: object = json.loads(content)
        except ValueError:
            sys.exit("Malformed published release response")
        if not is_expected_published_release(document, release_id, tag):
            sys.exit(f"Release {release_id} is not published for tag {tag}")
        return
    expected = verified_digests(content)
    if args.list_names:
        sys.stdout.write("".join(f"{name}\n" for name in expected))
    elif args.list_pending:
        matching = matching_asset_names(
            expected, json.loads(args.list_pending.read_bytes())
        )
        if matching is None:
            sys.exit("Malformed release asset listing")
        sys.stdout.write(
            "".join(f"{name}\n" for name in expected if name not in matching)
        )
    elif not release_matches_verified_assets(
        expected, json.loads(args.listing.read_bytes())
    ):
        sys.exit("Remote assets differ from the verified release files")


if __name__ == "__main__":
    main()
