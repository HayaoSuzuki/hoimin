"""Verify the required assets of a GitHub Release."""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
from collections.abc import Iterator
from enum import Enum
from pathlib import Path
from typing import NamedTuple, cast

MANIFEST = "SHA256SUMS"
ROW = re.compile(r"([0-9a-f]{64})  ([A-Za-z0-9_.-]+)")


class AssetState(Enum):
    STARTER = "starter"
    UPLOADED = "uploaded"


def parse_state[T: Enum](kind: type[T], value: object) -> T | None:
    """Treat unknown GitHub states as insufficient evidence for a release action."""
    if not isinstance(value, str):
        return None
    try:
        return kind(value)
    except ValueError:
        return None


class ReleaseAsset(NamedTuple):
    id: int
    state: AssetState
    digest: object

    def matches(self, digest: str) -> bool:
        return self.state is AssetState.UPLOADED and self.digest == digest


class ReplacementAction(Enum):
    KEEP = "keep"
    UPLOAD = "upload"
    REPLACE = "replace"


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


def is_expected_release(
    document: object, release_id: str, tag: str, *, draft: bool
) -> bool:
    if not isinstance(document, dict):
        return False
    observed_id = document.get("id")
    return (
        type(observed_id) is int
        and str(observed_id) == release_id
        and document.get("tag_name") == tag
        and document.get("draft") is draft
        and document.get("prerelease") is False
    )


def required_asset_rows(
    expected: dict[str, str], pages: object
) -> dict[str, ReleaseAsset] | None:
    required: dict[str, ReleaseAsset] = {}
    ids: set[int] = set()
    try:
        for asset in listing_rows(pages):
            name = asset.get("name")
            asset_id = asset.get("id")
            if (
                not isinstance(name, str)
                or type(asset_id) is not int
                or asset_id <= 0
                or asset_id in ids
            ):
                return None
            ids.add(asset_id)
            if name not in expected:
                continue
            state = parse_state(AssetState, asset.get("state"))
            if name in required or state is None:
                return None
            required[name] = ReleaseAsset(asset_id, state, asset.get("digest"))
    except TypeError:
        return None
    return required


def matching_asset_names(expected: dict[str, str], pages: object) -> set[str] | None:
    required = required_asset_rows(expected, pages)
    if required is None:
        return None
    return {name for name, asset in required.items() if asset.matches(expected[name])}


def draft_uploads(
    expected: dict[str, str], pages: object
) -> dict[str, int | None] | None:
    if pages == []:
        return None
    required = required_asset_rows(expected, pages)
    if required is None:
        return None
    return {
        name: required[name].id if name in required else None
        for name, digest in expected.items()
        if name not in required or not required[name].matches(digest)
    }


def release_matches_verified_assets(expected: dict[str, str], pages: object) -> bool:
    return matching_asset_names(expected, pages) == expected.keys()


def print_draft_uploads(plan: dict[str, int | None] | None) -> None:
    if plan is None:
        sys.exit("Malformed release asset listing")
    sys.stdout.write(
        "".join(
            f"{name} {asset_id if asset_id is not None else '-'}\n"
            for name, asset_id in plan.items()
        )
    )


def run_asset_command(content: bytes, args: argparse.Namespace) -> None:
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
    elif args.plan_upload:
        print_draft_uploads(
            draft_uploads(expected, json.loads(args.plan_upload.read_bytes()))
        )
    else:
        if not release_matches_verified_assets(
            expected, json.loads(args.listing.read_bytes())
        ):
            sys.exit("Remote assets differ from the verified release files")
        if args.print_manifest_sha256:
            sys.stdout.write(expected[MANIFEST].removeprefix("sha256:") + "\n")


def verify_release_identity(
    content: bytes,
    release_id: str,
    tag: str,
    *,
    draft: bool,
) -> dict[str, object]:
    try:
        document: object = json.loads(content)
    except ValueError:
        sys.exit("Malformed release response")
    if not is_expected_release(document, release_id, tag, draft=draft):
        sys.exit(
            f"Expected release {release_id} for tag {tag} "
            f"with draft={json.dumps(draft)} and prerelease=false"
        )
    return cast("dict[str, object]", document)


def replacement_action(
    expected: dict[str, str], pages: object, name: str, planned_id: str
) -> ReplacementAction:
    if name not in expected:
        sys.exit(f"Unknown release asset {name}")
    match draft_uploads({name: expected[name]}, pages):
        case None:
            sys.exit("Malformed draft response asset listing")
        case plan if name not in plan:
            return ReplacementAction.KEEP
        case plan:
            observed_id = plan[name]
    match observed_id:
        case None:
            return ReplacementAction.UPLOAD
        case _ if str(observed_id) == planned_id:
            return ReplacementAction.REPLACE
        case _:
            sys.exit(
                f"Release asset {name} now uses ID {observed_id}, expected {planned_id}"
            )


def verify_response_assets(
    release: dict[str, object], manifest: Path, replacement: list[str] | None
) -> None:
    expected = verified_digests(manifest.read_bytes())
    pages = [release.get("assets")]
    if replacement is not None:
        name, planned_id = replacement
        sys.stdout.write(
            replacement_action(expected, pages, name, planned_id).value + "\n"
        )
    elif not release_matches_verified_assets(expected, pages):
        sys.exit("Release response assets differ from the verified release files")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input_file", type=Path)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--find-release", metavar="TAG")
    action.add_argument("--verify-draft", nargs=2, metavar=("ID", "TAG"))
    action.add_argument("--verify-published", nargs=2, metavar=("ID", "TAG"))
    action.add_argument("--list-names", action="store_true")
    action.add_argument("--list-pending", type=Path)
    action.add_argument("--plan-upload", type=Path)
    action.add_argument("--listing", type=Path)
    parser.add_argument("--print-manifest-sha256", action="store_true")
    parser.add_argument("--verified-manifest", type=Path)
    parser.add_argument("--replacement-target", nargs=2, metavar=("NAME", "ID"))
    args = parser.parse_args()
    if args.print_manifest_sha256 and args.listing is None:
        parser.error("--print-manifest-sha256 requires --listing")
    if args.verified_manifest is not None and not (
        args.verify_draft or args.verify_published
    ):
        parser.error(
            "--verified-manifest requires --verify-draft or --verify-published"
        )
    if args.replacement_target is not None and (
        args.verify_draft is None or args.verified_manifest is None
    ):
        parser.error(
            "--replacement-target requires --verify-draft and --verified-manifest"
        )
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
    if selector := args.verify_draft or args.verify_published:
        release_id, tag = selector
        release = verify_release_identity(
            content,
            release_id,
            tag,
            draft=args.verify_draft is not None,
        )
        if args.verified_manifest is not None:
            verify_response_assets(
                release, args.verified_manifest, args.replacement_target
            )
        return
    run_asset_command(content, args)


if __name__ == "__main__":
    main()
