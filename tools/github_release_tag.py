"""Verify the commit currently named by a GitHub release tag."""

from __future__ import annotations

import argparse
import json
import re
import shutil
import subprocess

from tools.ci_selection import object_mapping
from tools.release_policy import SEMVER

OID = re.compile(r"[a-f0-9]{40}")


def read_github_object(gh: str, endpoint: str) -> dict[str, object]:
    response = subprocess.run(  # noqa: S603 -- resolved executable and validated endpoint
        [gh, "api", "--method", "GET", endpoint],
        capture_output=True,
        check=True,
        timeout=120,
    )
    return object_mapping(json.loads(response.stdout))


def check_tag_commit(gh: str, repository: str, tag: str, commit: str) -> None:
    if re.fullmatch("v" + SEMVER, tag) is None or OID.fullmatch(commit) is None:
        msg = "Expected a stable release tag and a full Git commit SHA"
        raise ValueError(msg)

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
            or OID.fullmatch(tag_id) is None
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
        msg = f"GitHub tag {tag} does not resolve to the expected release commit"
        raise ValueError(msg)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repository", required=True)
    parser.add_argument("--tag", required=True)
    parser.add_argument("--commit", required=True)
    args = parser.parse_args()
    gh = shutil.which("gh")
    if gh is None:
        parser.exit(1, "GitHub CLI is required\n")
    try:
        check_tag_commit(gh, args.repository, args.tag, args.commit)
    except (KeyError, TypeError, ValueError, subprocess.SubprocessError) as error:
        parser.exit(1, f"Could not verify the GitHub release tag {args.tag}: {error}\n")


if __name__ == "__main__":
    main()
