"""Local GitHub CLI and signature services for the PyPI preparation step."""

from __future__ import annotations

import base64
import json
import sys
import zipfile
from enum import Enum
from functools import partial
from pathlib import Path
from unittest.mock import patch

from github_release_gh_fixture import AssetState, TagObservation
from test_pypi_provenance import recorded_bundle

from tools import pypi_provenance
from tools.ci_selection import object_mapping
from tools.pypi_release import sha256

RELEASES = "repos/HayaoSuzuki/hoimin/releases"
FIRST_ASSET_ID = 101
TAG_OBJECT = "a" * 40
GIT = "repos/HayaoSuzuki/hoimin/git"


class SourceSnapshot(Enum):
    CURRENT = "current"
    REPLACEMENT = "replacement"
    DIFFERENT_ASSET = "different_asset"
    MISSING_ASSET = "missing_asset"
    DUPLICATE_ID = "duplicate_id"
    DIFFERENT_DIGEST = "different_digest"
    NO_DIGESTS = "no_digests"
    PRERELEASE = "prerelease"
    DRAFT = "draft"
    WRONG_RELEASE = "wrong_release"
    RETAGGED = "retagged"
    UNAVAILABLE = "unavailable"


class WheelChange(Enum):
    NONE = "none"
    AFTER_PREPARATION = "after_preparation"
    WHILE_FETCHING_ATTESTATION = "while_fetching_attestation"


class Transfer(Enum):
    CURRENT = "current"
    CORRUPT = "corrupt"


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
    change = WheelChange(fixture["prepared_wheel_change"])

    def change_prepared_wheel(
        tag: str, release_json: Path, assets: Path, output: Path, **kwargs: str | None
    ) -> dict[str, str]:
        checksums = prepare_wheels(tag, release_json, assets, output, **kwargs)
        if change is WheelChange.AFTER_PREPARATION:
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
                replace_during_lookup=change is WheelChange.WHILE_FETCHING_ATTESTATION,
            ),
        ),
        patch.object(pypi_provenance.Attestation, "verify"),
    ):
        pypi_provenance.main()


def snapshot(scenario: SourceSnapshot) -> dict[str, object]:
    first_id = (
        FIRST_ASSET_ID + 100
        if scenario is SourceSnapshot.REPLACEMENT
        else FIRST_ASSET_ID
    )
    rows: list[dict[str, object]] = [
        {
            "id": index,
            "name": path.name,
            "state": AssetState.UPLOADED.value,
            "digest": f"sha256:{sha256(path)}",
        }
        for index, path in enumerate(sorted(Path("fixture-assets").iterdir()), first_id)
    ]
    record: dict[str, object] = {
        "id": 99 if scenario is SourceSnapshot.WRONG_RELEASE else 42,
        "tag_name": "v1.2.4" if scenario is SourceSnapshot.RETAGGED else "v1.2.3",
        "draft": scenario is SourceSnapshot.DRAFT,
        "prerelease": scenario is SourceSnapshot.PRERELEASE,
        "assets": rows,
    }
    match scenario:
        case SourceSnapshot.DIFFERENT_ASSET:
            rows[0]["id"] = 1101
        case SourceSnapshot.MISSING_ASSET:
            rows.pop()
        case SourceSnapshot.DUPLICATE_ID:
            rows[-1]["id"] = rows[0]["id"]
        case SourceSnapshot.DIFFERENT_DIGEST:
            rows[0]["digest"] = "sha256:" + "0" * 64
        case SourceSnapshot.NO_DIGESTS:
            for row in rows:
                row["digest"] = None
        case (
            SourceSnapshot.CURRENT
            | SourceSnapshot.REPLACEMENT
            | SourceSnapshot.PRERELEASE
            | SourceSnapshot.DRAFT
            | SourceSnapshot.WRONG_RELEASE
            | SourceSnapshot.RETAGGED
        ):
            pass
        case SourceSnapshot.UNAVAILABLE:
            sys.exit(1)
    return record


def github(arguments: list[str]) -> None:
    with Path("github-calls.jsonl").open("a") as output:
        output.write(json.dumps(arguments) + "\n")
    fixture = object_mapping(json.loads(Path("release-case.json").read_text()))
    initial = SourceSnapshot(fixture["initial"])
    final = SourceSnapshot(fixture["final"])
    remote_tag = TagObservation(fixture["remote_tag"])
    match arguments:
        case ["api", "--method", "GET", endpoint] if (
            endpoint == f"{RELEASES}/tags/v1.2.3"
        ):
            sys.stdout.write(json.dumps(snapshot(initial)))
        case ["api", "--method", "GET", endpoint] if endpoint == f"{RELEASES}/42":
            sys.stdout.write(json.dumps(snapshot(final)))
        case ["api", "--method", "GET", endpoint] if (
            endpoint == f"{GIT}/ref/tags/v1.2.3"
        ):
            if remote_tag is TagObservation.UNAVAILABLE:
                sys.exit(1)
            commit = {
                TagObservation.CURRENT: fixture["checkout_commit"],
                TagObservation.MOVED: fixture["other_commit"],
                TagObservation.ANNOTATED: TAG_OBJECT,
                TagObservation.INVALID: None,
            }[remote_tag]
            kind = "tag" if remote_tag is TagObservation.ANNOTATED else "commit"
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
            assert remote_tag is TagObservation.ANNOTATED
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
                FIRST_ASSET_ID + 100
                if initial is SourceSnapshot.REPLACEMENT
                else FIRST_ASSET_ID
            )
            offset = asset_id - first_id
            assert offset in range(len(paths))
            path = paths[offset]
            original = path.read_bytes()
            if (
                Transfer(fixture["transfer"]) is Transfer.CORRUPT
                and asset_id == FIRST_ASSET_ID
            ):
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
