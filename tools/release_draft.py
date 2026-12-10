"""Verify the required assets of a GitHub Release."""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
from pathlib import Path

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


def matching_asset_names(expected: dict[str, str], pages: object) -> set[str] | None:
    if not isinstance(pages, list):
        return None
    seen: set[str] = set()
    matching: set[str] = set()
    for page in pages:
        if not isinstance(page, list):
            return None
        for asset in page:
            if not isinstance(asset, dict) or not isinstance(
                name := asset.get("name"), str
            ):
                return None
            if name not in expected:
                continue
            state = asset.get("state")
            if name in seen or state not in ("uploaded", "starter"):
                return None
            seen.add(name)
            if state == "uploaded" and asset.get("digest") == expected[name]:
                matching.add(name)
    return matching


def release_matches_verified_assets(expected: dict[str, str], pages: object) -> bool:
    return matching_asset_names(expected, pages) == expected.keys()


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--list-names", action="store_true")
    action.add_argument("--list-pending", type=Path)
    action.add_argument("--listing", type=Path)
    args = parser.parse_args()
    expected = verified_digests(args.manifest.read_bytes())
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
