from __future__ import annotations

import hashlib
import json
import os
import zipfile
from collections import deque
from collections.abc import Mapping
from contextlib import chdir
from email import policy
from email.message import Message
from email.parser import BytesParser
from io import BytesIO
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import BinaryIO, Literal, TypedDict, cast
from unittest.mock import patch
from urllib.error import HTTPError

import pytest
import requests
import yaml
from test_pypi_artifact_handoff_oracle import inspect_download
from test_pypi_index_verification_oracle import COMMIT, NAMES, TAG, IndexReplay, record
from test_pypi_propagation_oracle import NORMAL
from test_pypi_provenance import build_attestation_bytes
from test_pypi_publication_oracle import invoke_release_cli, upload_eligible
from test_pypi_release import write_wheel

from tools import pypi_provenance
from tools.ci_selection import object_mapping

ROOT = Path(__file__).resolve().parents[1]
UPLOAD_URL = "https://test.pypi.org/legacy/"
TWINE_VERSION = "7.0.0"
PINNED_PUBLISHER = (
    "pypa/gh-action-pypi-publish@7245906fb61fa33a13554f9d5fb856fe61758086"
)
PUBLISH_ATTESTATION = {"fixture": "publish"}


class Expected(TypedDict):
    preparation: str
    result: str
    retained: list[int]
    requests: list[list[str | int]]
    next_inspection: str


class Fixture(TypedDict):
    schema: int
    mode: str
    id: str
    existing: list[int]
    final_input: str
    last_wheel: Literal["present", "absent", "orphan_attestation"]
    replies: list[list[str]]
    expected: Expected


class RepairInput(TypedDict):
    visible: list[int]
    retained: list[int]
    evidence: Literal["verified", "wrong_digest", "missing_proof"]


class RepairCase(TypedDict):
    repair: RepairInput
    expected: dict[str, object]


def transport_fixtures() -> list[Fixture]:
    return [cast("Fixture", row) for row in corpus_rows() if "repair" not in row]


def corpus_rows() -> list[dict[str, object]]:
    corpus = ROOT / "formal/HoiminOracle/corpus/pypi-upload-transport.jsonl"
    return [
        json.loads(line) for line in corpus.read_text(encoding="utf-8").splitlines()
    ]


def cases() -> list[object]:
    return [pytest.param(row, id=row["id"]) for row in transport_fixtures()]


def repair_cases() -> list[object]:
    return [
        pytest.param(row, id=str(row["id"])) for row in corpus_rows() if "repair" in row
    ]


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
        assert publish["continue-on-error"] is True
        inputs = publish["with"]
        assert (
            str(inputs.get("skip-existing", inputs.get("skip_existing", False))).lower()
            == "false"
        )
        assert (
            str(
                inputs.get("verify-metadata", inputs.get("verify_metadata", True))
            ).lower()
            == "true"
        )
        assert inputs["attestations"] is True


class RepositoryReplay:
    """Supply scripted HTTP replies after consuming each real multipart upload."""

    def __init__(self, paths: dict[str, Path], fixture: Fixture) -> None:
        self.paths = paths
        self.final_input = fixture["final_input"]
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
        expected_proofs = [PUBLISH_ATTESTATION]
        if filename != NAMES[-1] or self.final_input != "publish_only":
            expected_proofs.append(
                json.loads(build_attestation_bytes(filename, payload))
            )
        assert proofs == expected_proofs
        status, reason, signal = self.accept(filename, payload)
        self.requests.append([NAMES.index(filename), signal])
        response = requests.Response()
        response.raw = BytesIO()
        response.url = UPLOAD_URL
        response.status_code = status
        response.reason = reason
        return response


def write_wheel_input(path: Path, layout: str) -> None:
    write_wheel(path)
    if layout in {"invalid_metadata", "invalid_description"}:
        with zipfile.ZipFile(path) as archive:
            contents = {name: archive.read(name) for name in archive.namelist()}
        name = "hoimin-1.2.3.dist-info/METADATA"
        if layout == "invalid_metadata":
            contents[name] = contents[name].replace(
                b"Metadata-Version: 2.4", b"Metadata-Version: 9.9"
            )
        else:
            contents[name] = contents[name].replace(
                b"\n\nDescription\n",
                b"\nDescription-Content-Type: text/x-rst\n\n.. fixture-unknown::\n",
            )
        with zipfile.ZipFile(path, "w") as archive:
            for member, data in contents.items():
                archive.writestr(member, data)
    with zipfile.ZipFile(path, "a") as archive:
        archive.comment = path.name.encode()
    if layout not in {"no_attestations", "publish_only"}:
        sidecar = path.with_suffix(".whl.slsa.attestation")
        data = (
            b"{"
            if layout == "malformed_attestation"
            else build_attestation_bytes(path.name, path.read_bytes())
        )
        sidecar.write_bytes(data)


def add_publish_attestations(paths: dict[str, Path], final_input: str) -> None:
    # Represent the successful signer output locally after the metadata check.
    for name, path in paths.items():
        if name != NAMES[-1] or final_input != "no_attestations":
            path.with_suffix(".whl.publish.attestation").write_text(
                json.dumps(PUBLISH_ATTESTATION), encoding="utf-8"
            )


def run_pinned_batch(
    dist: Path, config: Path, replay: RepositoryReplay
) -> tuple[str, str]:
    twine = pytest.importorskip("twine")
    if twine.__version__ != TWINE_VERSION:
        pytest.skip(f"transport replay requires Twine {TWINE_VERSION}")
    check = pytest.importorskip("twine.commands.check")
    upload = pytest.importorskip("twine.commands.upload")
    exceptions = pytest.importorskip("twine.exceptions")
    paths = {path.name: path for path in dist.glob("*.whl")}
    config.write_text(
        "[distutils]\nindex-servers =\n    pypi\n[pypi]\n", encoding="utf-8"
    )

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

    preparation = "check_rejected"
    result = "request_failed"
    try:
        with patch.object(
            requests.Session, "request", autospec=True, side_effect=intercept
        ):
            if not check.main([str(path) for path in sorted(dist.iterdir())]):
                add_publish_attestations(paths, replay.final_input)
                preparation = "upload_rejected"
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
                preparation = "ready"
                result = "completed"
    except exceptions.InvalidDistribution as error:
        errors = {
            "invalid_metadata": "Invalid distribution metadata:",
            "malformed_attestation": "invalid JSON in attestation:",
            "no_attestations": "has no associated attestations",
        }
        message = errors.get(replay.final_input)
        if message is None or message not in str(error):
            raise
    except requests.ConnectionError:
        preparation = "ready"
    except requests.HTTPError as error:
        if error.response is None:
            raise
        preparation = "ready"
        result = (
            "duplicate"
            if error.response.reason == "File already exists"
            else "request_failed"
        )
    return preparation, result


def prepare_upload_files(fixture: Fixture, directory: Path) -> dict[str, Path]:
    directory.mkdir()
    names = NAMES if fixture["last_wheel"] == "present" else NAMES[:-1]
    for name in names:
        write_wheel_input(
            directory / name,
            fixture["final_input"] if name == NAMES[-1] else "complete",
        )
    if fixture["last_wheel"] == "orphan_attestation":
        (directory / (NAMES[-1] + ".slsa.attestation")).write_bytes(
            build_attestation_bytes(NAMES[-1], b"")
        )
    return {name: directory / name for name in names}


def assert_partial_release_blocks_verification_and_reinspection(
    tmp_path: Path, retained: dict[str, bytes]
) -> None:
    jobs = yaml.safe_load(
        (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
    )["jobs"]

    def fetch(url: str) -> dict[str, object]:
        assert url == f"https://test.pypi.org/pypi/hoimin/{TAG[1:]}/json"
        return {
            "urls": [
                {
                    "filename": name,
                    "digests": {"sha256": hashlib.sha256(data).hexdigest()},
                    "yanked": False,
                }
                for name, data in retained.items()
            ]
        }

    with (
        patch.object(pypi_provenance, "fetch_json", autospec=True, side_effect=fetch),
        chdir(tmp_path),
        pytest.raises(ValueError, match=r"^Expected 3 staged wheels$"),
    ):
        invoke_release_cli(jobs["testpypi"]["steps"][-1], "testpypi", "verify")

    retry = tmp_path / "retry"
    dist = retry / "dist"
    dist.mkdir(parents=True)
    for name, data in retained.items():
        (dist / name).write_bytes(data)
    write_wheel(dist / NAMES[-1])
    output = retry / "job-outputs"
    with (
        patch.object(pypi_provenance, "fetch_json", autospec=True, side_effect=fetch),
        chdir(retry),
        patch.dict(os.environ, GITHUB_OUTPUT=str(output)),
        pytest.raises(ValueError, match=r"^Partial or mismatching index publication"),
    ):
        invoke_release_cli(jobs["testpypi-inspect"]["steps"][-1], "testpypi", "inspect")
    assert not output.exists()


@pytest.mark.parametrize("fixture", cases())
def test_pinned_twine_batch_matches_lean(fixture: Fixture, tmp_path: Path) -> None:
    dist = tmp_path / "dist"
    incomplete = fixture["last_wheel"] != "present"
    staging = tmp_path / "staged" if incomplete else dist
    paths = prepare_upload_files(fixture, staging)
    if incomplete:
        # Recreate the download of the incomplete staged artifact before inspection.
        archive = tmp_path / "prepared.zip"
        with zipfile.ZipFile(archive, "w") as output:
            for path in sorted(staging.iterdir()):
                output.write(path, path.name)
        with zipfile.ZipFile(archive) as packaged:
            packaged.extractall(dist)
        paths = {name: dist / name for name in paths}
        assert inspect_download(dist, tmp_path, visible=False, index="testpypi") == (
            "invalid_upload_layout",
            False,
        )
        # Exercise Twine independently to retain the transport counterexample.
    replay = RepositoryReplay(paths, fixture)
    preparation, result = run_pinned_batch(dist, tmp_path / "pypirc", replay)
    expected = fixture["expected"]
    assert preparation == expected["preparation"]
    assert replay.requests == expected["requests"]
    assert sorted(NAMES.index(name) for name in replay.retained) == expected["retained"]
    assert result == expected["result"]
    if incomplete:
        assert_partial_release_blocks_verification_and_reinspection(
            tmp_path, replay.retained
        )


@pytest.mark.parametrize("second_visible", [False, True], ids=["stale-404", "visible"])
@pytest.mark.parametrize(
    "first_case",
    [
        "all_wheels_accepted",
        "final_connection_error_after_store_leaves_all_wheels",
    ],
)
def test_serial_dispatches_share_retained_wheels(
    tmp_path: Path, first_case: str, *, second_visible: bool
) -> None:
    fixtures = {fixture["id"]: fixture for fixture in transport_fixtures()}
    initial = fixtures[first_case]
    duplicate = fixtures["existing_complete_release_stops_at_first_duplicate"]
    jobs = yaml.safe_load(
        (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
    )["jobs"]
    inspect = "testpypi-inspect"
    publisher = jobs["testpypi-publish"]
    first, second = tmp_path / "first" / "dist", tmp_path / "second" / "dist"
    first.parent.mkdir()
    paths = prepare_upload_files(initial, first)
    contents = {name: path.read_bytes() for name, path in paths.items()}
    assert len(set(contents.values())) == len(NAMES)
    second.mkdir(parents=True)
    for path in first.iterdir():
        (second / path.name).write_bytes(path.read_bytes())
    repository = RepositoryReplay(paths, initial)

    def run_index(
        dist: Path, mode: Literal["inspect", "verify"], *, metadata_visible: bool
    ) -> str:
        replay = IndexReplay(
            dist,
            [NORMAL] * len(NAMES),
            contents={name: {"original": data} for name, data in contents.items()},
        )
        output = dist.parent / "job-outputs"
        output.unlink(missing_ok=True)

        def fetch(url: str) -> dict[str, object]:
            if url == f"{replay.base}/pypi/hoimin/{TAG[1:]}/json":
                if not metadata_visible or not repository.retained:
                    raise HTTPError(url, 404, "Not Found", Message(), None)
                assert repository.retained == contents
            return replay.fetch_json(url)

        with (
            replay.instrument(fetch=fetch),
            chdir(dist.parent),
            patch.dict(os.environ, GITHUB_OUTPUT=str(output)),
        ):
            job = inspect if mode == "inspect" else "testpypi"
            invoke_release_cli(jobs[job]["steps"][-1], "testpypi", mode)
        return output.read_text(encoding="utf-8") if output.is_file() else ""

    published = run_index(first, "inspect", metadata_visible=True)
    assert upload_eligible(inspect, publisher["steps"], published)
    initial_result = run_pinned_batch(first, first.parent / "pypirc", repository)
    expected = initial["expected"]
    assert initial_result == (expected["preparation"], expected["result"])
    assert repository.requests == expected["requests"]
    assert publisher["steps"][-1]["continue-on-error"] is True
    assert run_index(first, "verify", metadata_visible=True) == ""

    published = run_index(second, "inspect", metadata_visible=second_visible)
    if upload_eligible(inspect, publisher["steps"], published):
        assert not second_visible
        expected = duplicate["expected"]
        second_result = run_pinned_batch(second, second.parent / "pypirc", repository)
        assert second_result == (expected["preparation"], expected["result"])
        assert (
            repository.requests
            == initial["expected"]["requests"] + expected["requests"]
        )
    else:
        assert second_visible
        assert published == "published=true\n"
        assert repository.requests == initial["expected"]["requests"]
    assert run_index(second, "verify", metadata_visible=True) == ""
    assert repository.retained == contents


def missing_after_verifying_existing(dist: Path) -> list[str]:
    wheels = {path.name: path for path in dist.glob("*.whl")}
    assert wheels.keys() == set(NAMES)
    base = pypi_provenance.INDEXES["testpypi"]
    metadata = pypi_provenance.fetch_json(f"{base}/pypi/hoimin/{TAG[1:]}/json")
    records = metadata["urls"]
    assert isinstance(records, list)
    listed: set[str] = set()
    for row in records:
        name = object_mapping(row).get("filename")
        if not isinstance(name, str) or name not in wheels:
            msg = "Unexpected file in the index inventory"
            raise ValueError(msg)
        listed.add(name)
    if not listed:
        msg = "Unexpected file in the index inventory"
        raise ValueError(msg)
    existing = {
        name: pypi_provenance.sha256(wheel)
        for name, wheel in sorted(wheels.items())
        if name in listed
    }
    pypi_provenance.check_inventory(metadata, existing)
    with TemporaryDirectory() as temporary:
        for name, digest in existing.items():
            pypi_provenance.verify_index_wheel(
                f"{base}/integrity/hoimin/{TAG[1:]}/{name}/provenance",
                COMMIT,
                name,
                metadata,
                digest=digest,
                root=Path(temporary),
            )
    return sorted(wheels.keys() - listed)


@pytest.mark.parametrize("case", repair_cases())
def test_partial_release_repair_requires_verification_of_existing_wheels(
    case: RepairCase, tmp_path: Path
) -> None:
    baseline = next(
        row for row in transport_fixtures() if row["id"] == "all_wheels_accepted"
    )
    dist = tmp_path / "dist"
    paths = prepare_upload_files(baseline, dist)
    contents = {name: path.read_bytes() for name, path in paths.items()}
    assert len(set(contents.values())) == len(NAMES)
    index = IndexReplay(
        dist,
        [NORMAL] * len(NAMES),
        contents={name: {"original": data} for name, data in contents.items()},
    )
    repository = RepositoryReplay(paths, baseline)
    names = (*NAMES, f"hoimin-{TAG[1:]}.tar.gz")
    supplied = contents | {names[-1]: b"an unexpected source distribution"}
    repair = case["repair"]
    if repair["evidence"] == "wrong_digest":
        supplied[NAMES[0]] += b"different index bytes"
    repository.retained = {
        names[slot]: supplied[names[slot]] for slot in repair["retained"]
    }
    original_uploads = dict(repository.retained)
    index.records = [
        record(
            names[slot],
            hashlib.sha256(supplied[names[slot]]).hexdigest(),
            index.packages,
        )
        for slot in repair["visible"]
    ]

    def fetch(url: str) -> dict[str, object]:
        response = index.fetch_json(url)
        if repair["evidence"] == "missing_proof" and url.endswith(
            f"/{NAMES[0]}/provenance"
        ):
            bundles = response["attestation_bundles"]
            assert isinstance(bundles, list)
            bundle = object_mapping(bundles[0])
            bundle["attestations"] = []
            response["attestation_bundles"] = [bundle]
        return response

    plan = None
    result = None
    expected = case["expected"]
    with index.instrument(fetch=fetch):
        if expected["plan"] is None:
            diagnostic = {
                "wrong_digest": r"^Partial or mismatching index publication",
                "missing_proof": r"^Expected one SLSA and one publish attestation$",
                "verified": r"^Unexpected file in the index inventory$",
            }[repair["evidence"]]
            with pytest.raises(ValueError, match=diagnostic):
                missing_after_verifying_existing(dist)
        else:
            plan = missing_after_verifying_existing(dist)
    if plan is not None and plan:
        subset = tmp_path / "missing"
        subset.mkdir()
        for name in plan:
            for member in (
                paths[name],
                paths[name].with_suffix(".whl.slsa.attestation"),
            ):
                (subset / member.name).write_bytes(member.read_bytes())
        preparation, result = run_pinned_batch(subset, tmp_path / "pypirc", repository)
        assert preparation == "ready"
    assert {
        "plan": [names.index(name) for name in plan] if plan is not None else None,
        "upload": result,
        "requests": repository.requests,
        "retained": [
            slot for slot, name in enumerate(names) if name in repository.retained
        ],
    } == expected
    assert {
        name: repository.retained[name] for name in original_uploads
    } == original_uploads
    if plan is not None:
        index.records = [
            record(name, hashlib.sha256(data).hexdigest(), index.packages)
            for name, data in repository.retained.items()
        ]
        with index.instrument():
            assert pypi_provenance.verify_index("testpypi", TAG, COMMIT, dist)


@pytest.mark.parametrize("fixture", cases())
def test_fresh_inspection_of_retained_uploads_matches_lean(
    fixture: Fixture, tmp_path: Path
) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    expected = fixture["expected"]
    replay = IndexReplay(tmp_path, [NORMAL] * len(NAMES))
    retained_names = {NAMES[index] for index in expected["retained"]}
    replay.records = [
        record for record in replay.records if record["filename"] in retained_names
    ]

    def fetch(url: str) -> dict[str, object]:
        if url == f"{replay.base}/pypi/hoimin/{TAG[1:]}/json" and not replay.records:
            raise HTTPError(url, 404, "Not Found", Message(), None)
        response = replay.fetch_json(url)
        if fixture["final_input"] == "publish_only" and url.endswith(
            f"/{NAMES[-1]}/provenance"
        ):
            bundles = response["attestation_bundles"]
            assert isinstance(bundles, list)
            bundle = object_mapping(bundles[0])
            statements = bundle["attestations"]
            assert isinstance(statements, list)
            bundle["attestations"] = statements[1:]
            response["attestation_bundles"] = [bundle]
        return response

    try:
        with replay.instrument(fetch=fetch):
            published = pypi_provenance.verify_index(
                "testpypi", TAG, COMMIT, tmp_path, allow_missing=True
            )
        actual = "verified" if published else "absent"
    except ValueError as error:
        message = str(error)
        if (
            message
            == "Partial or mismatching index publication; refusing automatic repair"
        ):
            actual = "incomplete"
        elif message == "Expected one SLSA and one publish attestation":
            actual = "invalid_attestations"
        else:
            raise
    assert actual == expected["next_inspection"]
    downloads = [offset for signal, offset in replay.events if signal == "download"]
    assert downloads == (
        [0, 1, 2] if actual in {"verified", "invalid_attestations"} else []
    )
    if actual == "invalid_attestations":
        assert [
            offset for signal, offset in replay.events if signal == "verify_build"
        ] == [0, 1]
