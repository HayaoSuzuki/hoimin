from __future__ import annotations

import base64
import hashlib
import io
import json
import os
import subprocess
import sys
import tempfile
from collections.abc import Callable, Generator
from contextlib import contextmanager
from email.message import Message
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import Literal, TypedDict, override
from unittest.mock import patch
from urllib.error import HTTPError

import pytest
from pypi_attestations import Attestation, VerificationError
from sigstore.models import Bundle
from sigstore.verify import Verifier
from test_pypi_provenance import index_data, recorded_bundle
from test_pypi_release import PLATFORMS

from tools import pypi_provenance
from tools.ci_selection import object_mapping
from tools.release_file import NonRegularReleaseFileError

ROOT = Path(__file__).resolve().parents[1]
TAG = "v1.2.3"
COMMIT = "a" * 40
IndexName = Literal["testpypi", "pypi"]
ENDPOINTS: dict[IndexName, tuple[str, str]] = {
    "testpypi": (
        "https://test.pypi.org",
        "https://test-files.pythonhosted.org/packages/",
    ),
    "pypi": ("https://pypi.org", "https://files.pythonhosted.org/packages/"),
}
NAMES = tuple(sorted(f"hoimin-1.2.3-py3-none-{p}.whl" for p in PLATFORMS))
Digest = Literal["original", "updated"]
CONTENTS: dict[Digest, bytes] = {
    "original": b"local build A",
    "updated": b"local build B",
}


class Wheel(TypedDict):
    reported: Digest
    at_inventory: Digest
    downloaded: Digest
    at_download_check: Digest
    statement: Digest
    at_statement_check: Digest


class Fixture(TypedDict):
    schema: int
    mode: str
    id: str
    wheels: list[Wheel]
    expected: dict[str, object]


def cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/pypi-index-verification.jsonl"
    rows = map(json.loads, corpus.read_text(encoding="utf-8").splitlines())
    return [pytest.param(row, id=row["id"]) for row in rows if "access" not in row]


def record(name: str, digest: str, packages: str) -> dict[str, object]:
    return {
        "filename": name,
        "digests": {"sha256": digest},
        "yanked": False,
        "url": packages + name,
    }


class IndexReplay:
    def __init__(
        self,
        directory: Path,
        wheels: list[Wheel],
        index: IndexName = "testpypi",
        *,
        contents: dict[str, dict[Digest, bytes]] | None = None,
    ) -> None:
        self.directory = directory
        self.contents = dict.fromkeys(NAMES, CONTENTS) if contents is None else contents
        self.base, self.packages = ENDPOINTS[index]
        self.wheels = dict(zip(NAMES, wheels, strict=True))
        self.events: list[list[str | int]] = []
        self.records = [
            record(name, self.digest(name, wheel["reported"]), self.packages)
            for name, wheel in reversed(self.wheels.items())
        ]
        self.attestation = Attestation.from_bundle(
            Bundle.from_json(json.dumps(recorded_bundle()))
        ).model_dump(mode="json")
        for name, wheel in self.wheels.items():
            (directory / name).write_bytes(self.contents[name][wheel["at_inventory"]])

    def digest(self, name: str, observed: Digest) -> str:
        return hashlib.sha256(self.contents[name][observed]).hexdigest()

    def emit(self, operation: str, name: str) -> None:
        self.events.append([operation, NAMES.index(name)])

    def fetch_json(self, url: str) -> dict[str, object]:
        if url == f"{self.base}/pypi/hoimin/{TAG[1:]}/json":
            self.events.append(["release_metadata", 0])
            return {"urls": self.records}
        name = url.split("/")[-2]
        assert url == f"{self.base}/integrity/hoimin/{TAG[1:]}/{name}/provenance"
        self.emit("provenance", name)
        wheel = self.wheels[name]
        (self.directory / name).write_bytes(
            self.contents[name][wheel["at_statement_check"]]
        )
        return index_data(
            url,
            self.records,
            self.attestation,
            "valid",
            statement_digest=self.digest(name, wheel["statement"]),
        )

    def urlopen(self, url: str, *, timeout: int) -> io.BytesIO:
        assert timeout == 120
        name = url.removeprefix(self.packages)
        assert url == self.packages + name
        self.emit("download", name)
        wheel = self.wheels[name]
        (self.directory / name).write_bytes(
            self.contents[name][wheel["at_download_check"]]
        )
        return io.BytesIO(self.contents[name][wheel["downloaded"]])

    # Stub the signature service while keeping Attestation.verify's comparison
    # against the real downloaded distribution and real statement parser.
    def verify_dsse(self, bundle: Bundle, _policy: object) -> tuple[str, bytes]:
        envelope = json.loads(bundle.to_json())["dsseEnvelope"]
        payload = base64.b64decode(envelope["payload"], validate=True)
        name = json.loads(payload)["subject"][0]["name"]
        self.emit("verify_statement", name)
        payload_type = envelope["payloadType"]
        assert isinstance(payload_type, str)
        return payload_type, payload

    def verify_build(self, wheel: Path, bundle: Path, commit: str) -> None:
        assert commit == COMMIT
        assert (
            wheel.read_bytes()
            == self.contents[wheel.name][self.wheels[wheel.name]["downloaded"]]
        )
        value = Attestation.from_bundle(
            Bundle.from_json(bundle.read_text(encoding="utf-8"))
        )
        statement = pypi_provenance.statement_of(value.model_dump(mode="json"))
        assert statement["predicateType"] == pypi_provenance.SLSA
        assert statement["subject"] == [
            {
                "name": wheel.name,
                "digest": {
                    "sha256": self.digest(
                        wheel.name, self.wheels[wheel.name]["downloaded"]
                    )
                },
            }
        ]
        self.emit("verify_build", wheel.name)

    @contextmanager
    def instrument(
        self, *, fetch: Callable[[str], dict[str, object]] | None = None
    ) -> Generator[None]:
        sha256 = pypi_provenance.sha256

        def observed_sha256(wheel: Path) -> str:
            operation = (
                "local_digest"
                if wheel.parent == self.directory
                else "downloaded_digest"
            )
            self.emit(operation, wheel.name)
            return sha256(wheel)

        def authenticated_payloads(**_options: object) -> IndexReplay:
            return self

        with (
            patch.object(
                pypi_provenance, "sha256", autospec=True, side_effect=observed_sha256
            ),
            patch.object(
                pypi_provenance,
                "fetch_json",
                autospec=True,
                side_effect=fetch or self.fetch_json,
            ),
            patch.object(
                pypi_provenance.urllib.request,
                "urlopen",
                autospec=True,
                side_effect=self.urlopen,
            ),
            patch.object(
                Verifier,
                "production",
                autospec=True,
                side_effect=authenticated_payloads,
            ),
            patch.object(
                pypi_provenance,
                "verify_build",
                autospec=True,
                side_effect=self.verify_build,
            ),
        ):
            yield


@pytest.mark.parametrize("fixture", cases())
def test_index_digest_observations_match_lean(fixture: Fixture, tmp_path: Path) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    replay = IndexReplay(tmp_path, fixture["wheels"])
    result = "verified"
    try:
        with replay.instrument():
            assert pypi_provenance.verify_index("testpypi", TAG, COMMIT, tmp_path)
    except VerificationError as error:
        if (
            str(error)
            != "Verification failed: subject does not match distribution digest"
        ):
            raise
        result = "distribution_mismatch"
    except ValueError as error:
        outcomes = {
            "Partial or mismatching index publication; refusing automatic repair": (
                "inventory_mismatch"
            ),
            "Downloaded index wheel differs from GitHub wheel": "download_mismatch",
            "Expected exactly one matching wheel subject": "subject_mismatch",
        }
        result = outcomes.get(str(error), "")
        if not result:
            raise
    assert {"result": result, "events": replay.events} == fixture["expected"]


def test_propagation_retry_keeps_first_inventory_digest(tmp_path: Path) -> None:
    original: Wheel = {
        "reported": "original",
        "at_inventory": "original",
        "downloaded": "original",
        "at_download_check": "original",
        "statement": "original",
        "at_statement_check": "original",
    }
    replacement: Wheel = {
        "reported": "updated",
        "at_inventory": "updated",
        "downloaded": "updated",
        "at_download_check": "updated",
        "statement": "updated",
        "at_statement_check": "updated",
    }
    replay = IndexReplay(tmp_path, [original] * len(NAMES))
    name = NAMES[0]
    stalled = False

    def fetch(url: str) -> dict[str, object]:
        nonlocal stalled
        if url.endswith("/provenance") and not stalled:
            stalled = True
            replay.emit("provenance", name)
            replay.wheels[name] = replacement
            (tmp_path / name).write_bytes(CONTENTS["updated"])
            replay.records[-1] = record(
                name, replay.digest(name, "updated"), replay.packages
            )
            raise HTTPError(url, 404, "Not Found", Message(), None)
        return replay.fetch_json(url)

    with (
        replay.instrument(fetch=fetch),
        patch.object(pypi_provenance.time, "sleep", autospec=True) as wait,
        pytest.raises(ValueError, match="Partial or mismatching index publication"),
    ):
        pypi_provenance.verify_with_propagation(
            "testpypi", TAG, COMMIT, tmp_path, allow_missing=False
        )
    wait.assert_called_once()
    assert replay.events == [
        *[["local_digest", index] for index in range(len(NAMES))],
        ["release_metadata", 0],
        ["download", 0],
        ["downloaded_digest", 0],
        ["provenance", 0],
        ["release_metadata", 0],
    ]


class IndexFileReplay(IndexReplay):
    def __init__(self, root: Path, event: str) -> None:
        staged = root / "staged"
        staged.mkdir()
        original: Wheel = {
            "reported": "original",
            "at_inventory": "original",
            "downloaded": "original",
            "at_download_check": "original",
            "statement": "original",
            "at_statement_check": "original",
        }
        super().__init__(staged, [original] * len(NAMES))
        self.root = root
        self.event = event
        self.workspace = root
        self.peer = root / "peer"
        self.peer.write_bytes(b"unrelated publication data")

    @contextmanager
    def record_workspace(self, *, prefix: str) -> Generator[str]:
        with TemporaryDirectory(prefix=prefix, dir=self.root) as temporary:
            self.workspace = Path(temporary)
            yield temporary

    @contextmanager
    def install_links(self) -> Generator[None]:
        path_open = Path.open

        def inject(  # noqa: PLR0913, PLR0917 -- Retain the Path.open signature.
            path: Path,
            mode: str = "r",
            buffering: int = -1,
            encoding: str | None = None,
            errors: str | None = None,
            newline: str | None = None,
        ) -> io.IOBase:
            if path.parent == self.workspace and mode in {"w", "wb", "x", "xb"}:
                target_matches = (
                    path.name == NAMES[0]
                    if self.event == "occupied_download"
                    else self.event == "occupied_bundle" and path.suffix == ".json"
                )
                if target_matches:
                    os.link(self.peer, path)
            stream = path_open(path, mode, buffering, encoding, errors, newline)
            assert isinstance(stream, io.IOBase)
            return stream

        with patch.object(Path, "open", inject):
            yield

    @override
    def fetch_json(self, url: str) -> dict[str, object]:
        data = super().fetch_json(url)
        if url.endswith(f"/{NAMES[0]}/provenance"):
            path = self.workspace / NAMES[0]
            if self.event == "first_distribution_fifo":
                to_pipe(path)
            elif self.event == "first_distribution_changed":
                path.write_bytes(CONTENTS["updated"])
            elif self.event == "clean_publish_first":
                bundles = data["attestation_bundles"]
                assert isinstance(bundles, list)
                attestations = object_mapping(bundles[0])["attestations"]
                assert isinstance(attestations, list)
                attestations.reverse()
        return data

    @override
    def verify_build(self, wheel: Path, bundle: Path, commit: str) -> None:
        super().verify_build(wheel, bundle, commit)
        if wheel.name == NAMES[0] and self.event == "second_distribution_fifo":
            to_pipe(wheel)

    def attempt(self) -> str:
        try:
            verified = pypi_provenance.verify_with_propagation(
                "testpypi", TAG, COMMIT, self.directory, allow_missing=False
            )
        except FileExistsError:
            return "occupied"
        except NonRegularReleaseFileError:
            return "nonregular"
        except VerificationError as error:
            if "subject does not match distribution digest" not in str(error):
                raise
            return "distribution_mismatch"
        assert verified
        return "verified"

    def run(self) -> dict[str, object]:
        before = {path.name: path.read_bytes() for path in self.directory.iterdir()}
        peer_before = self.peer.read_bytes()
        with (
            self.instrument(),
            self.install_links(),
            patch.object(tempfile, "TemporaryDirectory", self.record_workspace),
            patch.object(pypi_provenance.time, "sleep", autospec=True) as wait,
        ):
            outcome = self.attempt()
        return {
            "result": outcome,
            "events": self.events,
            "peer_changed": self.peer.read_bytes() != peer_before,
            "staged_unchanged": before
            == {path.name: path.read_bytes() for path in self.directory.iterdir()},
            "waits": wait.call_count,
        }


def to_pipe(path: Path) -> None:
    assert hasattr(os, "mkfifo")
    path.unlink()
    os.mkfifo(path)


def file_access_cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/pypi-index-verification.jsonl"
    rows = map(json.loads, corpus.read_text(encoding="utf-8").splitlines())
    return [pytest.param(row, id=row["id"]) for row in rows if row.get("access")]


@pytest.mark.parametrize("fixture", file_access_cases())
def test_index_file_access_matches_lean(tmp_path: Path, fixture: Fixture) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    event = fixture["id"]
    if event.endswith("_fifo") and not hasattr(os, "mkfifo"):
        pytest.skip("named pipes require mkfifo")
    script = """\
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path.cwd() / "tests"))
from test_pypi_index_verification_oracle import IndexFileReplay

print(json.dumps(IndexFileReplay(Path(sys.argv[1]), sys.argv[2]).run()))
"""
    completed = subprocess.run(  # noqa: S603 -- Fixed script and local fixture paths.
        [sys.executable, "-c", script, str(tmp_path), event],
        cwd=ROOT,
        capture_output=True,
        text=True,
        check=False,
        timeout=8,
    )
    assert completed.returncode == 0, completed.stderr
    assert json.loads(completed.stdout) == fixture["expected"]
