"""Local command doubles for release dispatch and preparation replay."""

from __future__ import annotations

import json
import os
import sys
from pathlib import Path
from typing import TypedDict, cast


class Child(TypedDict):
    id: int
    attempt: int
    tag: int
    checkout: int


class Server(TypedDict):
    main: int
    attempts: int
    waiting: list[int]
    runs: list[Child]


def read_server(path: Path) -> Server:
    return cast("Server", json.loads(path.read_text()))


def accept(server: Server, attempt: int) -> None:
    server["runs"].append(
        {
            "id": len(server["runs"]) + 1,
            "attempt": attempt,
            "tag": 1,
            "checkout": server["main"],
        }
    )


def submit() -> int:
    reply = os.environ["DISPATCH_REPLY"]
    assert reply in {"refused", "accepted", "accepted_without_reply", "unresolved"}
    path = Path("server.json")
    server = read_server(path)
    server["attempts"] += 1
    attempt = server["attempts"]
    if reply == "unresolved":
        server["waiting"].append(attempt)
    if reply in {"accepted", "accepted_without_reply"}:
        accept(server, attempt)
    path.write_text(json.dumps(server))
    return 0 if reply == "accepted" else 1


def cli(tool: str, args: list[str]) -> int:
    if tool == "uv":
        assert args == [
            "run",
            "--frozen",
            "--no-sync",
            "python",
            "-m",
            "tools.pypi_provenance",
            "stage",
            "--tag",
            "v1.2.3",
            "--commit",
            os.environ["EXPECTED_TAG_COMMIT"],
            "--directory",
            "release-assets",
            "--release-json",
            "release.json",
            "--output",
            "dist",
        ]
        assert Path("release-assets").is_dir()
        assert json.loads(Path("release.json").read_text())["tagName"] == "v1.2.3"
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
            "pypi_production=true",
        ]:
            return submit()
        case ["release", "view", "v1.2.3", "--json", "tagName,isDraft,isPrerelease"]:
            sys.stdout.write(
                json.dumps(
                    {"tagName": "v1.2.3", "isDraft": False, "isPrerelease": False}
                )
            )
        case [
            "release",
            "download",
            "v1.2.3",
            "--pattern",
            "*.whl",
            "--pattern",
            "SHA256SUMS",
            "--dir",
            "release-assets",
        ]:
            Path("release-assets").mkdir()
        case _:
            msg = f"unsupported fixture command: {args}"
            raise ValueError(msg)
    return 0


if __name__ == "__main__":
    sys.exit(cli(sys.argv[1], sys.argv[2:]))
