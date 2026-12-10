"""Verify the required assets of a GitHub Release draft before publishing."""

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


def draft_matches_verified_assets(expected: dict[str, str], pages: object) -> bool:
    if not isinstance(pages, list):
        return False
    checked: set[str] = set()
    for page in pages:
        if not isinstance(page, list):
            return False
        for asset in page:
            if not isinstance(asset, dict) or not isinstance(
                name := asset.get("name"), str
            ):
                return False
            if name not in expected:
                continue
            if (
                name in checked
                or asset.get("state") != "uploaded"
                or asset.get("digest") != expected[name]
            ):
                return False
            checked.add(name)
    return checked == expected.keys()


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--list-names", action="store_true")
    action.add_argument("--listing", type=Path)
    args = parser.parse_args()
    expected = verified_digests(args.manifest.read_bytes())
    if args.list_names:
        sys.stdout.write("".join(f"{name}\n" for name in expected))
    elif not draft_matches_verified_assets(
        expected, json.loads(args.listing.read_bytes())
    ):
        sys.exit("Draft assets differ from the verified release files")


if __name__ == "__main__":
    main()
