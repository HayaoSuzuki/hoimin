from __future__ import annotations

import json
from collections import deque
from collections.abc import Mapping
from email import policy
from email.message import Message
from email.parser import BytesParser
from io import BytesIO
from pathlib import Path
from typing import BinaryIO, TypedDict
from urllib.error import HTTPError

import pytest
import requests
import yaml
from test_pypi_index_verification_oracle import COMMIT, NAMES, TAG, IndexReplay
from test_pypi_propagation_oracle import NORMAL
from test_pypi_release import write_wheel

from tools import pypi_provenance

ROOT = Path(__file__).resolve().parents[1]
UPLOAD_URL = "https://test.pypi.org/legacy/"
TWINE_VERSION = "7.0.0"
PINNED_PUBLISHER = (
    "pypa/gh-action-pypi-publish@7245906fb61fa33a13554f9d5fb856fe61758086"
)
ATTESTATIONS = [{"fixture": "original build"}, {"fixture": "publish"}]


class Expected(TypedDict):
    result: str
    retained: list[int]
    requests: list[list[str | int]]
    next_inspection: str


class Fixture(TypedDict):
    schema: int
    mode: str
    id: str
    existing: list[int]
    replies: list[list[str]]
    expected: Expected


def cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/pypi-upload-transport.jsonl"
    rows = map(json.loads, corpus.read_text(encoding="utf-8").splitlines())
    return [pytest.param(row, id=row["id"]) for row in rows]


def test_transport_replay_matches_release_publisher_pin() -> None:
    path = ROOT / ".github/workflows/release.yml"
    jobs = yaml.safe_load(path.read_text(encoding="utf-8"))["jobs"]
    for job in ("testpypi-publish", "pypi-publish"):
        publish = next(
            step
            for step in jobs[job]["steps"]
            if step.get("uses", "").startswith("pypa/gh-action-pypi-publish@")
        )
        assert publish["uses"] == PINNED_PUBLISHER
        assert publish["with"].get("skip-existing", False) is False
        assert publish["with"]["attestations"] is True


class RepositoryReplay:
    """Supply scripted HTTP replies after consuming each real multipart upload."""

    def __init__(self, paths: dict[str, Path], fixture: Fixture) -> None:
        self.paths = paths
        self.replies = dict(zip(NAMES, map(deque, fixture["replies"]), strict=True))
        self.retained = {
            NAMES[index]: paths[NAMES[index]].read_bytes()
            for index in fixture["existing"]
        }
        self.requests: list[list[str | int]] = []

    def accept(self, filename: str, data: bytes) -> tuple[int, str, str]:
        if filename in self.retained:
            return 400, "File already exists", "http_400_duplicate"
        replies = self.replies[filename]
        effect = replies.popleft() if replies else "accepted"
        if effect in {"accepted", "stored_then_unavailable", "lost_after_store"}:
            self.retained[filename] = data
        match effect:
            case "accepted":
                return 200, "OK", "http_200"
            case "refused":
                return 400, "File refused", "http_400_refused"
            case "unavailable" | "stored_then_unavailable":
                return 503, "Service unavailable", "http_503"
            case "lost_after_store" | "lost_before_store":
                self.requests.append([NAMES.index(filename), "connection_error"])
                msg = "scripted connection loss after the request body"
                raise requests.ConnectionError(msg)
            case _:
                pytest.fail(f"unexpected index reply: {effect}")

    def post(self, content_type: str, body: bytes) -> requests.Response:
        message = BytesParser(policy=policy.default).parsebytes(
            f"Content-Type: {content_type}\r\n\r\n".encode("ascii") + body
        )
        parts = {
            part.get_param("name", header="content-disposition"): part
            for part in message.iter_parts()
        }
        assert parts[":action"].get_content() == "file_upload"
        content = parts["content"]
        filename = content.get_filename()
        assert isinstance(filename, str)
        assert filename in self.paths
        payload = content.get_content()
        assert payload == self.paths[filename].read_bytes()
        proofs = json.loads(parts["attestations"].get_content())
        assert proofs == ATTESTATIONS
        status, reason, signal = self.accept(filename, payload)
        self.requests.append([NAMES.index(filename), signal])
        response = requests.Response()
        response.raw = BytesIO()
        response.url = UPLOAD_URL
        response.status_code = status
        response.reason = reason
        return response


@pytest.mark.parametrize("fixture", cases())
def test_pinned_twine_batch_matches_lean(
    fixture: Fixture, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    twine = pytest.importorskip("twine")
    if twine.__version__ != TWINE_VERSION:
        pytest.skip(f"transport replay requires Twine {TWINE_VERSION}")
    upload = pytest.importorskip("twine.commands.upload")
    dist = tmp_path / "dist"
    dist.mkdir()
    paths = {name: dist / name for name in NAMES}
    for path in paths.values():
        write_wheel(path)
        for predicate, value in zip(("build", "publish"), ATTESTATIONS, strict=True):
            path.with_suffix(f".whl.{predicate}.attestation").write_text(
                json.dumps(value), encoding="utf-8"
            )
    config = tmp_path / "pypirc"
    config.write_text(
        "[distutils]\nindex-servers =\n    pypi\n[pypi]\n", encoding="utf-8"
    )
    replay = RepositoryReplay(paths, fixture)

    def intercept(
        _session: requests.Session,
        method: str,
        url: str,
        *,
        data: BinaryIO,
        headers: Mapping[str, str],
        **_options: object,
    ) -> requests.Response:
        # No requests from this invocation are sent to a server.
        assert method == "POST"
        assert url == UPLOAD_URL
        return replay.post(headers["Content-Type"], data.read())

    monkeypatch.setattr(requests.Session, "request", intercept)
    result = "completed"
    try:
        upload.main(
            [
                "--config-file",
                str(config),
                "--repository-url",
                UPLOAD_URL,
                "--repository",
                "pypi",
                "--non-interactive",
                "--username",
                "__token__",
                "--password",
                "pypi-local-fixture",
                "--attestations",
                "--disable-progress-bar",
                *(str(path) for path in sorted(dist.iterdir())),
            ]
        )
    except requests.ConnectionError:
        result = "request_failed"
    except requests.HTTPError as error:
        if error.response is None:
            raise
        result = (
            "duplicate"
            if error.response.reason == "File already exists"
            else "request_failed"
        )
    expected = fixture["expected"]
    assert replay.requests == expected["requests"]
    assert sorted(NAMES.index(name) for name in replay.retained) == expected["retained"]
    assert result == expected["result"]


@pytest.mark.parametrize("fixture", cases())
def test_fresh_inspection_of_retained_uploads_matches_lean(
    fixture: Fixture, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    expected = fixture["expected"]
    replay = IndexReplay(tmp_path, [NORMAL] * len(NAMES))
    retained_names = {NAMES[index] for index in expected["retained"]}
    replay.records = [
        record for record in replay.records if record["filename"] in retained_names
    ]
    replay.instrument(monkeypatch)

    def fetch(url: str) -> dict[str, object]:
        if url == f"{replay.base}/pypi/hoimin/{TAG[1:]}/json" and not replay.records:
            raise HTTPError(url, 404, "Not Found", Message(), None)
        return replay.fetch_json(url)

    monkeypatch.setattr(pypi_provenance, "fetch_json", fetch)
    try:
        published = pypi_provenance.verify_index(
            "testpypi", TAG, COMMIT, tmp_path, allow_missing=True
        )
        actual = "verified" if published else "absent"
    except ValueError as error:
        if (
            str(error)
            != "Partial or mismatching index publication; refusing automatic repair"
        ):
            raise
        actual = "incomplete"
    assert actual == expected["next_inspection"]
    downloads = [offset for signal, offset in replay.events if signal == "download"]
    assert downloads == ([0, 1, 2] if actual == "verified" else [])
