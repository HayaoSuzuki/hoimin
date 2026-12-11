"""Local GitHub CLI and signature services for the PyPI preparation step."""

from __future__ import annotations

import base64
import json
import sys
import zipfile
from functools import partial
from pathlib import Path
from unittest.mock import patch

from test_pypi_provenance import recorded_bundle

from tools import pypi_provenance
from tools.ci_selection import object_mapping
from tools.pypi_release import sha256

RELEASES = "repos/HayaoSuzuki/hoimin/releases"
FIRST_ASSET_ID = 101
TAG_OBJECT = "a" * 40
GIT = "repos/HayaoSuzuki/hoimin/git"


def replace_wheel(wheel: Path) -> None:
    with zipfile.ZipFile(wheel, "a") as archive:
        archive.writestr("hoimin/local_rebuild.py", "generation = 3\n")


def signature_service(
    arguments: list[str],
    *,
    cwd: Path | None = None,
    replace_during_lookup: bool = False,
) -> None:
    with Path("signature-calls.jsonl").open("a") as output:
        output.write(json.dumps(arguments) + "\n")
    if arguments[:2] == ["attestation", "download"]:
        assert cwd is not None
        wheel = Path(arguments[2])
        if replace_during_lookup:
            replace_wheel(wheel)
        bundle = recorded_bundle()
        envelope = object_mapping(bundle["dsseEnvelope"])
        statement = object_mapping(
            json.loads(base64.b64decode(str(envelope["payload"])))
        )
        statement["subject"] = [
            {"name": wheel.name, "digest": {"sha256": sha256(wheel)}}
        ]
        envelope["payload"] = base64.b64encode(json.dumps(statement).encode()).decode()
        bundle["dsseEnvelope"] = envelope
        (cwd / "original.jsonl").write_text(json.dumps(bundle) + "\n")
    else:
        assert arguments[:2] == ["attestation", "verify"], arguments


def stage(arguments: list[str]) -> None:
    assert arguments[:6] == [
        "run",
        "--frozen",
        "--no-sync",
        "python",
        "-m",
        "tools.pypi_provenance",
    ]
    fixture = object_mapping(json.loads(Path("release-case.json").read_text()))
    stage_wheels = pypi_provenance.stage
    prepare_wheels = pypi_provenance.prepare_wheels
    change = fixture["prepared_wheel_change"]

    def change_prepared_wheel(
        tag: str, release_json: Path, assets: Path, output: Path, **kwargs: str | None
    ) -> dict[str, str]:
        checksums = prepare_wheels(tag, release_json, assets, output, **kwargs)
        if change == "after_preparation":
            replace_wheel(min(output.glob("*.whl")))
        return checksums

    def stage_after_download(
        tag: str,
        commit: str,
        assets: Path,
        release_json: Path,
        output: Path,
        **kwargs: str | None,
    ) -> None:
        if fixture["replace_local_manifest"]:
            with (assets / "SHA256SUMS").open("a") as manifest:
                manifest.write(f"{'0' * 64}  other-release-asset.tar.gz\n")
        stage_wheels(tag, commit, assets, release_json, output, **kwargs)

    with (
        patch.object(sys, "argv", [sys.argv[0], *arguments[6:]]),
        patch.object(pypi_provenance, "stage", side_effect=stage_after_download),
        patch.object(
            pypi_provenance, "prepare_wheels", side_effect=change_prepared_wheel
        ),
        patch.object(
            pypi_provenance,
            "run_gh",
            side_effect=partial(
                signature_service,
                replace_during_lookup=change == "while_fetching_attestation",
            ),
        ),
        patch.object(pypi_provenance.Attestation, "verify"),
    ):
        pypi_provenance.main()


def snapshot(scenario: str) -> dict[str, object]:
    first_id = FIRST_ASSET_ID + 100 if scenario == "replacement" else FIRST_ASSET_ID
    rows: list[dict[str, object]] = [
        {
            "id": index,
            "name": path.name,
            "state": "uploaded",
            "digest": f"sha256:{sha256(path)}",
        }
        for index, path in enumerate(sorted(Path("fixture-assets").iterdir()), first_id)
    ]
    record: dict[str, object] = {
        "id": 42,
        "tag_name": "v1.2.3",
        "draft": False,
        "prerelease": False,
        "assets": rows,
    }
    status = {
        "prerelease": {"prerelease": True},
        "draft": {"draft": True},
        "wrong_release": {"id": 99},
        "retagged": {"tag_name": "v1.2.4"},
    }
    if scenario in status:
        record.update(status[scenario])
        return record
    match scenario:
        case "different_asset":
            rows[0]["id"] = 1101
        case "missing_asset":
            rows.pop()
        case "duplicate_id":
            rows[-1]["id"] = rows[0]["id"]
        case "different_digest":
            rows[0]["digest"] = "sha256:" + "0" * 64
        case "no_digests":
            for row in rows:
                row["digest"] = None
        case "current" | "replacement":
            pass
        case _:
            msg = f"Unexpected release scenario: {scenario}"
            raise ValueError(msg)
    return record


def github(arguments: list[str]) -> None:
    with Path("github-calls.jsonl").open("a") as output:
        output.write(json.dumps(arguments) + "\n")
    fixture = object_mapping(json.loads(Path("release-case.json").read_text()))
    initial, final = str(fixture["initial"]), str(fixture["final"])
    match arguments:
        case ["api", "--method", "GET", endpoint] if (
            endpoint == f"{RELEASES}/tags/v1.2.3"
        ):
            sys.stdout.write(json.dumps(snapshot(initial)))
        case ["api", "--method", "GET", endpoint] if endpoint == f"{RELEASES}/42":
            if final == "unavailable":
                sys.exit(1)
            sys.stdout.write(json.dumps(snapshot(final)))
        case ["api", "--method", "GET", endpoint] if (
            endpoint == f"{GIT}/ref/tags/v1.2.3"
        ):
            remote_tag = fixture["remote_tag"]
            if remote_tag == "unavailable":
                sys.exit(1)
            commit = {
                "current": fixture["checkout_commit"],
                "moved": fixture["other_commit"],
                "annotated": TAG_OBJECT,
                "invalid": None,
            }[str(remote_tag)]
            kind = "tag" if remote_tag == "annotated" else "commit"
            sys.stdout.write(
                json.dumps(
                    {
                        "ref": "refs/tags/v1.2.3",
                        "object": {"type": kind, "sha": commit},
                    }
                )
            )
        case ["api", "--method", "GET", endpoint] if (
            endpoint == f"{GIT}/tags/{TAG_OBJECT}"
        ):
            assert fixture["remote_tag"] == "annotated"
            sys.stdout.write(
                json.dumps(
                    {
                        "sha": TAG_OBJECT,
                        "object": {"type": "commit", "sha": fixture["checkout_commit"]},
                    }
                )
            )
        case [
            "api",
            "--method",
            "GET",
            "-H",
            "Accept: application/octet-stream",
            endpoint,
        ]:
            assert endpoint.startswith(f"{RELEASES}/assets/"), arguments
            asset_id = int(endpoint.removeprefix(f"{RELEASES}/assets/"))
            paths = sorted(Path("fixture-assets").iterdir())
            first_id = (
                FIRST_ASSET_ID + 100 if initial == "replacement" else FIRST_ASSET_ID
            )
            offset = asset_id - first_id
            assert offset in range(len(paths))
            path = paths[offset]
            original = path.read_bytes()
            if fixture["transfer"] == "corrupt" and asset_id == FIRST_ASSET_ID:
                original += b"unexpected bytes"
            sys.stdout.buffer.write(original)
        case _:
            msg = f"Unexpected GitHub request: {arguments}"
            raise ValueError(msg)


if __name__ == "__main__":
    executable, *parameters = sys.argv[1:]
    if executable == "gh":
        github(parameters)
    else:
        assert executable == "uv"
        stage(parameters)
