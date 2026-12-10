"""Verify the required assets of a GitHub Release draft before publishing."""

from __future__ import annotations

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
    digests = {MANIFEST: f"sha256:{hashlib.sha256(content).hexdigest()}"}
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


if __name__ == "__main__":
    expected = verified_digests(Path(sys.argv[1]).read_bytes())
    pages = json.loads(Path(sys.argv[2]).read_bytes())
    if not draft_matches_verified_assets(expected, pages):
        sys.exit("Draft assets differ from the verified release files")
