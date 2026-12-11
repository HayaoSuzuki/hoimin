"""Fetch the immutable asset IDs of a published GitHub release for PyPI."""

from __future__ import annotations

import json
import re
import shutil
import subprocess
from dataclasses import dataclass
from pathlib import Path

from tools.ci_selection import object_mapping
from tools.pypi_release import release_wheel_names, sha256
from tools.release_draft import MANIFEST, is_expected_release, listing_rows


@dataclass(frozen=True, slots=True)
class Asset:
    id: int
    digest: str | None


def read_github_object(gh: str, endpoint: str) -> dict[str, object]:
    response = subprocess.run(  # noqa: S603 -- resolved executable and validated endpoint
        [gh, "api", "--method", "GET", endpoint],
        capture_output=True,
        check=True,
        timeout=120,
    )
    return object_mapping(json.loads(response.stdout))


def check_tag_commit(gh: str, repository: str, tag: str, commit: str) -> None:
    endpoint = f"repos/{repository}/git"
    tag_ref = read_github_object(gh, f"{endpoint}/ref/tags/{tag}")
    if tag_ref.get("ref") != f"refs/tags/{tag}":
        msg = f"Unexpected GitHub tag ref for {tag}"
        raise ValueError(msg)

    target = object_mapping(tag_ref["object"])
    seen: set[str] = set()
    while target.get("type") == "tag":
        tag_id = target.get("sha")
        if (
            not isinstance(tag_id, str)
            or re.fullmatch(r"[a-f0-9]{40}", tag_id) is None
            or tag_id in seen
        ):
            msg = f"Invalid GitHub annotated tag object ID for {tag}"
            raise ValueError(msg)
        seen.add(tag_id)
        annotated = read_github_object(gh, f"{endpoint}/tags/{tag_id}")
        if annotated.get("sha") != tag_id:
            msg = f"Unexpected GitHub annotated tag object for {tag}"
            raise ValueError(msg)
        target = object_mapping(annotated["object"])
    if target.get("type") != "commit" or target.get("sha") != commit:
        msg = f"GitHub tag {tag} does not resolve to the checked-out release commit"
        raise ValueError(msg)


def snapshot_assets(release: dict[str, object], expected: set[str]) -> dict[str, Asset]:
    assets: dict[str, Asset] = {}
    ids: set[int] = set()
    for row in listing_rows([release.get("assets")]):
        name, asset_id = row.get("name"), row.get("id")
        if (
            not isinstance(name, str)
            or type(asset_id) is not int
            or asset_id <= 0
            or asset_id in ids
        ):
            msg = "Invalid or duplicate GitHub release asset ID"
            raise ValueError(msg)
        ids.add(asset_id)
        if name != MANIFEST and not name.endswith(".whl"):
            continue
        if name not in expected or name in assets or row.get("state") != "uploaded":
            msg = f"Unexpected, duplicate or incomplete GitHub release asset: {name}"
            raise ValueError(msg)
        digest = row.get("digest")
        if digest is not None and (
            not isinstance(digest, str)
            or re.fullmatch(r"sha256:[a-f0-9]{64}", digest) is None
        ):
            msg = f"Invalid GitHub release asset digest for {name}"
            raise ValueError(msg)
        assets[name] = Asset(asset_id, digest)
    if assets.keys() != expected:
        msg = "GitHub release is missing required wheels or the checksum manifest"
        raise ValueError(msg)
    return assets


def check_published_release(release: object, release_id: int, tag: str) -> None:
    if not is_expected_release(release, str(release_id), tag, draft=False):
        msg = "expected a matching published, non-prerelease GitHub Release"
        raise ValueError(msg)


def download_asset(gh: str, endpoint: str, path: Path) -> str:
    with path.open("xb") as output:
        subprocess.run(  # noqa: S603 -- resolved executable and validated asset ID
            [
                gh,
                "api",
                "--method",
                "GET",
                "-H",
                "Accept: application/octet-stream",
                endpoint,
            ],
            check=True,
            stdout=output,
        )
    return f"sha256:{sha256(path)}"


def check_digest(name: str, asset: Asset, actual: str) -> None:
    if asset.digest is not None and asset.digest != actual:
        msg = f"GitHub release asset digest mismatch for {name}"
        raise ValueError(msg)


def download_release_source(
    repository: str, tag: str, commit: str, directory: Path
) -> tuple[Path, Path]:
    expected = release_wheel_names(tag) | {MANIFEST}
    gh = shutil.which("gh")
    if gh is None:
        msg = "GitHub CLI is required"
        raise FileNotFoundError(msg)

    endpoint = f"repos/{repository}/releases"
    initial = read_github_object(gh, f"{endpoint}/tags/{tag}")
    release_id = initial.get("id")
    if type(release_id) is not int or release_id <= 0:
        msg = "Invalid GitHub release ID"
        raise ValueError(msg)
    check_published_release(initial, release_id, tag)
    selected = snapshot_assets(initial, expected)

    assets = directory / "assets"
    assets.mkdir()
    downloaded: dict[str, str] = {}
    for name, asset in selected.items():
        actual = download_asset(gh, f"{endpoint}/assets/{asset.id}", assets / name)
        check_digest(name, asset, actual)
        downloaded[name] = actual

    final = read_github_object(gh, f"{endpoint}/{release_id}")
    check_published_release(final, release_id, tag)
    current = snapshot_assets(final, expected)
    for name, asset in current.items():
        if asset.id != selected[name].id:
            msg = f"GitHub release asset ID changed for {name}"
            raise ValueError(msg)
        check_digest(name, asset, downloaded[name])

    check_tag_commit(gh, repository, tag, commit)
    metadata = directory / "release.json"
    metadata.write_text(
        json.dumps(
            {
                "tagName": final["tag_name"],
                "isDraft": final["draft"],
                "isPrerelease": final["prerelease"],
            }
        ),
        encoding="utf-8",
    )
    return assets, metadata
