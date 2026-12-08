from __future__ import annotations

import hashlib
import json
from contextlib import ExitStack
from dataclasses import dataclass, field
from pathlib import Path
from typing import IO, Any, TypedDict
from unittest.mock import patch

import pytest
from sbom_fixtures import COMMIT, attach_sboms
from test_release import release_assets

from tools import release, sbom

ROOT = Path(__file__).resolve().parents[1]
LOCK_PROPERTY = "hoimin:lock:sha256"
ASSET_PROPERTY = "hoimin:artifact:sha256"
ASSET_NAME_PROPERTY = "hoimin:artifact:name"
ORIGINAL_SUMS = b"previous verified release\n"
VERSION = "1.2.3"


class Document(TypedDict, total=False):
    kind: str
    claim: str | None
    declared_asset: str
    graph_ok: bool
    revision: int


class Pair(TypedDict):
    checked_report: Document
    checked_asset: str
    lock_read: Document
    hashed_report: Document
    hashed_asset: str
    report_passed_probe: bool
    asset_passed_probe: bool


class Fixture(TypedDict):
    schema: int
    mode: str
    id: str
    pairs: list[Pair]
    manifest: str
    expected: str


def cases() -> list[object]:
    path = ROOT / "formal/HoiminOracle/corpus/sbom-assembly.jsonl"
    rows = [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()]
    return [pytest.param(row, id=row["id"]) for row in rows]


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def document_bytes(
    document: Document,
    source: bytes,
    claims: dict[str, str],
    assets: dict[str, bytes | None],
) -> bytes | None:
    if document["kind"] != "json":
        return {"bad_json": b"{", "empty": b"", "absent": None}[document["kind"]]
    data = json.loads(source)
    data["version"] += document["revision"]
    if not document["graph_ok"]:
        data["dependencies"] = []
    properties = sbom.properties(data["metadata"]["properties"])
    claim = document["claim"]
    if claim is None:
        del properties[LOCK_PROPERTY]
    else:
        properties[LOCK_PROPERTY] = claims[claim]
    declared_asset = assets[document["declared_asset"]]
    assert declared_asset is not None
    properties[ASSET_PROPERTY] = sha(declared_asset)
    data["metadata"]["properties"] = [
        {"name": name, "value": value} for name, value in properties.items()
    ]
    return json.dumps(data).encode("utf-8")


def materialize(path: Path, content: bytes | None) -> None:
    if content is None:
        path.unlink(missing_ok=True)
    else:
        path.write_bytes(content)


def bytes_at_probe(
    content: bytes | None, *, passed: bool, original: bytes
) -> bytes | None:
    if passed and not bool(content):
        assert original
        return original
    assert passed == bool(content)
    return content


@dataclass(frozen=True)
class PairFiles:
    asset: Path
    checked_report: bytes | None
    checked_asset: bytes | None
    lock_read: bytes | None
    report_at_probe: bytes | None
    asset_at_probe: bytes | None
    hashed_report: bytes | None
    hashed_asset: bytes | None


@dataclass
class AssemblyReplay:
    directory: Path
    pairs: dict[Path, PairFiles]
    claims: dict[str, str]
    pending: Path | None = None
    stage: str = "preflight"
    sampled: dict[Path, str] = field(default_factory=dict)
    late_changes: dict[Path, bytes | None] = field(default_factory=dict)

    def run(self, mocks: ExitStack, *, verify: bool) -> str:
        validate = sbom.validate
        read_text = Path.read_text
        open_file = Path.open

        def validate_and_replace(path: Path, asset: Path, *identity: str) -> None:
            assert self.pending is None
            self.stage = "validation"
            pair = self.pairs[path]
            assert asset == pair.asset
            materialize(path, pair.checked_report)
            materialize(asset, pair.checked_asset)
            validate(path, asset, *identity)
            materialize(path, pair.lock_read)
            self.pending = path
            self.stage = "lock_read"

        def sample_and_replace(
            path: Path, encoding: str | None = None, errors: str | None = None
        ) -> str:
            text = read_text(path, encoding=encoding, errors=errors)
            if path == self.pending:
                self.sampled[path] = text
                pair = self.pairs[path]
                materialize(path, pair.report_at_probe)
                materialize(pair.asset, pair.asset_at_probe)
                self.pending = None
            return text

        def open_after_probe(  # noqa: PLR0913, PLR0917 -- Match Path.open's signature.
            path: Path,
            mode: str = "r",
            buffering: int = -1,
            encoding: str | None = None,
            errors: str | None = None,
            newline: str | None = None,
        ) -> IO[Any]:
            if (
                mode == "rb"
                and path in self.late_changes
                and len(self.sampled) == len(self.pairs)
            ):
                self.stage = "hash_open"
                materialize(path, self.late_changes.pop(path))
            return open_file(path, mode, buffering, encoding, errors, newline)

        mocks.enter_context(
            patch.object(
                sbom, "validate", autospec=True, side_effect=validate_and_replace
            )
        )
        mocks.enter_context(
            patch.object(
                Path, "read_text", autospec=True, side_effect=sample_and_replace
            )
        )
        mocks.enter_context(
            patch.object(Path, "open", autospec=True, side_effect=open_after_probe)
        )
        try:
            release.checksums(self.directory, VERSION, COMMIT, verify=verify)
        except (ValueError, KeyError, FileNotFoundError) as error:
            return self.classify(error)

        assert list(self.sampled) == list(self.pairs)
        observed = {
            sbom.properties(json.loads(text)["metadata"]["properties"])[LOCK_PROPERTY]
            for text in self.sampled.values()
        }
        assert len(observed) == 1
        claim = next(iter(observed))
        return f"accepted:{self.claims[claim]}"

    def classify(self, error: ValueError | KeyError | FileNotFoundError) -> str:
        if str(error) == "SBOMs describe different Cargo.lock files":
            return "different_locks"
        if str(error).startswith("empty or non-file release asset:"):
            return "unreadable_hash"
        if str(error) == "SHA256SUMS does not match the validated release assets":
            return "manifest_mismatch"
        if self.stage == "validation":
            return "invalid_report"
        if self.stage == "lock_read":
            return "unreadable_lock_claim"
        if self.stage == "hash_open" and isinstance(error, FileNotFoundError):
            return "unreadable_hash"
        raise error


def arrange(reports: list[Path], fixtures: list[Pair]) -> AssemblyReplay:
    replay = AssemblyReplay(reports[0].parent, {}, {})
    for path, pair in zip(reports, fixtures, strict=True):
        source = path.read_bytes()
        metadata = sbom.properties(json.loads(source)["metadata"]["properties"])
        asset = path.with_name(metadata[ASSET_NAME_PROPERTY])
        data = {
            "bytes_0": asset.read_bytes(),
            "bytes_1": b"replacement asset bytes\n",
            "empty": b"",
            "absent": None,
        }
        claims = {
            "digest_0": metadata[LOCK_PROPERTY],
            "digest_1": "f" * 64,
            "malformed_0": "not a digest",
            "malformed_1": "a different malformed digest",
        }
        assert len(set(claims.values())) == len(claims)
        replay.claims |= {value: token for token, value in claims.items()}
        hashed_report = document_bytes(pair["hashed_report"], source, claims, data)
        hashed_asset = data[pair["hashed_asset"]]
        report_at_probe = bytes_at_probe(
            hashed_report, passed=pair["report_passed_probe"], original=source
        )
        asset_at_probe = bytes_at_probe(
            hashed_asset, passed=pair["asset_passed_probe"], original=asset.read_bytes()
        )
        if report_at_probe != hashed_report:
            replay.late_changes[path] = hashed_report
        if asset_at_probe != hashed_asset:
            replay.late_changes[asset] = hashed_asset
        replay.pairs[path] = PairFiles(
            asset,
            document_bytes(pair["checked_report"], source, claims, data),
            data[pair["checked_asset"]],
            document_bytes(pair["lock_read"], source, claims, data),
            report_at_probe,
            asset_at_probe,
            hashed_report,
            hashed_asset,
        )
    return replay


def manifest_bytes(files: dict[Path, bytes | None]) -> bytes:
    lines = []
    for path, data in sorted(files.items(), key=lambda entry: entry[0].name):
        assert data is not None
        lines.append(f"{sha(data)}  {path.name}\n")
    return "".join(lines).encode("utf-8")


@pytest.mark.parametrize("fixture", cases())
def test_sbom_assembly_matches_lean(fixture: Fixture, tmp_path: Path) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    assets = release_assets(tmp_path)
    reports = {path.name: path for path in attach_sboms(assets)}
    ordered = [
        reports[sbom.filename(VERSION, platform, kind)]
        for platform in release.PLATFORMS
        for kind in sbom.KINDS
    ]
    replay = arrange(ordered, fixture["pairs"])
    manifest = tmp_path / "SHA256SUMS"
    hashed = {path: pair.hashed_report for path, pair in replay.pairs.items()}
    hashed.update({pair.asset: pair.hashed_asset for pair in replay.pairs.values()})
    mode = fixture["manifest"]
    match mode:
        case "verify_checked":
            checked = {path: pair.checked_report for path, pair in replay.pairs.items()}
            checked.update(
                {pair.asset: pair.checked_asset for pair in replay.pairs.values()}
            )
            before = manifest_bytes(checked)
        case "verify_hashed":
            before = manifest_bytes(hashed)
        case "verify_missing":
            before = None
        case _:
            assert mode == "write"
            before = ORIGINAL_SUMS
    materialize(manifest, before)
    with ExitStack() as mocks:
        actual = replay.run(mocks, verify=mode != "write")

    assert actual == fixture["expected"]
    if actual.startswith("accepted:"):
        assert {path: path.read_bytes() for path in hashed} == hashed
        assert manifest.read_bytes() == manifest_bytes(hashed)
    if mode != "write" or not actual.startswith("accepted:"):
        assert (manifest.read_bytes() if manifest.exists() else None) == before
