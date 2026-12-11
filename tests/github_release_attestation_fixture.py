"""Local double for verification of the digest and identity in a signed bundle."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("group", choices=("attestation",))
    parser.add_argument("operation", choices=("verify",))
    parser.add_argument("file", type=Path)
    parser.add_argument("--bundle", type=Path, required=True)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--signer-workflow")
    parser.add_argument("--source-digest")
    parser.add_argument("--signer-digest")
    parser.add_argument("--deny-self-hosted-runners", action="store_true")
    parser.add_argument("--format")
    args = parser.parse_args()
    commit = os.environ["COMMIT"]
    if not args.file.is_file():
        return 1
    subjects = json.loads(args.bundle.read_text())
    observed = "sha256:" + hashlib.sha256(args.file.read_bytes()).hexdigest()
    if args.format is not None:
        assert args.format == "json"
        assert args.signer_workflow == "owner/project/.github/workflows/release.yml"
        assert args.source_digest == commit
        assert args.signer_digest == commit
        assert args.deny_self_hosted_runners
    if (
        observed not in subjects.values()
        or args.repo != "owner/project"
        or args.source_digest not in (None, commit)
    ):
        return 1
    print("[]")  # noqa: T201 -- fixture models gh stdout
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
