"""Local command doubles for release dispatch and preparation replay."""

from __future__ import annotations

import json
import os
import sys
from pathlib import Path
from typing import TypedDict, cast

MANIFEST_DIGESTS = {1: "e" * 64}


class Request(TypedDict):
    attempt: int
    tag: int
    release_commit: int
    manifest_sha256: int


class Child(Request):
    id: int
    checkout: int


class Server(TypedDict):
    main: int
    attempts: int
    waiting: list[Request]
    runs: list[Child]


def read_server(path: Path) -> Server:
    return cast("Server", json.loads(path.read_text()))


def accept(server: Server, request: Request) -> None:
    server["runs"].append(
        {
            "id": len(server["runs"]) + 1,
            **request,
            "checkout": server["main"],
        }
    )


def submit(release_commit: str, manifest_sha256: str) -> int:
    reply = os.environ["DISPATCH_REPLY"]
    assert reply in {"refused", "accepted", "accepted_without_reply", "unresolved"}
    path = Path("server.json")
    server = read_server(path)
    server["attempts"] += 1
    revisions = json.loads(Path("revisions.json").read_text())
    request: Request = {
        "attempt": server["attempts"],
        "tag": 1,
        "release_commit": revisions[release_commit],
        "manifest_sha256": next(
            key for key, digest in MANIFEST_DIGESTS.items() if digest == manifest_sha256
        ),
    }
    if reply == "unresolved":
        server["waiting"].append(request)
    if reply in {"accepted", "accepted_without_reply"}:
        accept(server, request)
    path.write_text(json.dumps(server))
    return 0 if reply == "accepted" else 1


def cli(tool: str, args: list[str]) -> int:
    if tool == "uv":
        expected = [
            "run",
            "--frozen",
            "--no-sync",
            "python",
            "-m",
            "tools.pypi_provenance",
            "stage-release",
            "--tag",
            "v1.2.3",
            "--commit",
            os.environ["EXPECTED_TAG_COMMIT"],
            "--output",
            "dist",
            "--manifest-sha256",
            os.environ["EXPECTED_MANIFEST_SHA256"],
        ]
        assert args == expected
        dist = Path("dist")
        dist.mkdir()
        cleanup = os.environ.get("STAGE_FIXTURE_CLEANUP")
        if cleanup is not None:
            assert cleanup in {"ok", "failed"}
            for wheel in ("macos.whl", "manylinux.whl", "windows.whl"):
                (dist / wheel).write_bytes(b"wheel fixture")
                (dist / f"{wheel}.slsa.attestation").write_bytes(b"attestation fixture")
            if cleanup == "failed":
                return 23
        return 0

    assert tool == "gh"
    Path("dispatch-args.json").write_text(json.dumps(args))
    match args:
        case [
            "workflow",
            "run",
            "release.yml",
            "--ref",
            "main",
            "-f",
            "pypi_tag=v1.2.3",
            "-f",
            expected_commit,
            "-f",
            expected_manifest,
            "-f",
            "pypi_production=true",
        ] if expected_commit.startswith(
            "pypi_commit="
        ) and expected_manifest.startswith("pypi_manifest_sha256="):
            return submit(
                expected_commit.removeprefix("pypi_commit="),
                expected_manifest.removeprefix("pypi_manifest_sha256="),
            )
        case _:
            msg = f"unsupported fixture command: {args}"
            raise ValueError(msg)
    return 0


if __name__ == "__main__":
    sys.exit(cli(sys.argv[1], sys.argv[2:]))
