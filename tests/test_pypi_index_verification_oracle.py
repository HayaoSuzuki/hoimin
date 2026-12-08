from __future__ import annotations

import base64
import hashlib
import io
import json
from collections.abc import Callable, Generator
from contextlib import contextmanager
from pathlib import Path
from typing import Literal, TypedDict
from unittest.mock import patch

import pytest
from pypi_attestations import Attestation, VerificationError
from sigstore.models import Bundle
from sigstore.verify import Verifier
from test_pypi_provenance import index_data, recorded_bundle
from test_pypi_release import PLATFORMS

from tools import pypi_provenance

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
    return [pytest.param(row, id=row["id"]) for row in rows]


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
