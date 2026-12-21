from __future__ import annotations

import base64
import copy
import hashlib
import io
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import urllib.error
import zipfile
from collections.abc import Callable, Generator
from contextlib import contextmanager, nullcontext
from email.message import Message
from functools import partial
from operator import setitem
from pathlib import Path
from typing import Literal
from unittest.mock import DEFAULT, create_autospec, patch

import pytest
import yaml
from hypothesis import given, settings
from hypothesis import strategies as st
from pypi_attestations import (
    Attestation,
    Distribution,
    GitHubPublisher,
    VerificationError,
)
from pytest_mock import MockerFixture
from sigstore.models import Bundle
from sigstore.verify import policy
from test_pypi_release import (
    PLATFORMS,
    BoundaryCase,
    directory_boundary_cases,
    replace_copy_draft,
    write_checksums,
    write_wheel,
)

from tools import (
    pypi_provenance,
    pypi_release,
    pypi_release_source,
    pypi_staging,
    release_staging,
)
from tools.ci_selection import object_mapping
from tools.pypi_provenance import fetch_json as fetch_json_spec

ROOT = Path(__file__).resolve().parents[1]


def test_propagation_uses_capped_exponential_backoff() -> None:
    unavailable = urllib.error.HTTPError(
        "https://pypi.org/", 404, "Not Found", Message(), None
    )
    with (
        patch.object(
            pypi_provenance, "verify_index", side_effect=[unavailable] * 4 + [True]
        ),
        patch.object(pypi_provenance.time, "sleep") as sleep,
        patch.object(pypi_provenance.time, "monotonic", return_value=0),
    ):
        result = pypi_provenance.verify_with_propagation(
            "pypi", "v0.4.2", "a" * 40, Path("dist"), allow_missing=False
        )

    assert result is True
    assert [call.args[0] for call in sleep.call_args_list] == [10, 20, 40, 60]


@settings(max_examples=20)
@given(failures=st.integers(min_value=0, max_value=11))
def test_propagation_verification_waits_for_delayed_publication(failures: int) -> None:
    unavailable = urllib.error.HTTPError(
        "https://test.pypi.org/pypi/hoimin/0.4.2/json",
        404,
        "Not Found",
        Message(),
        None,
    )
    responses = [unavailable] * failures + [True]
    clock = [0.0]

    def advance(seconds: float) -> None:
        clock[0] += seconds

    with (
        patch.object(pypi_provenance, "verify_index", side_effect=responses) as verify,
        patch.object(pypi_provenance.time, "sleep", side_effect=advance) as sleep,
        patch.object(pypi_provenance.time, "monotonic", side_effect=lambda: clock[0]),
    ):
        result = pypi_provenance.verify_with_propagation(
            "testpypi", "v0.4.2", "a" * 40, Path("dist"), allow_missing=False
        )

    assert result is True
    assert verify.call_count == failures + 1
    assert sleep.call_count == failures
    assert sum(call.args[0] for call in sleep.call_args_list) <= 600


def test_propagation_backoff_exhausts_budget_with_shortened_final_sleep() -> None:
    expected_delays = [10, 20, 40] + [60] * 8 + [50]
    unavailable = urllib.error.HTTPError(
        "https://pypi.org/", 404, "Not Found", Message(), None
    )
    clock = [0.0]

    def advance(seconds: float) -> None:
        clock[0] += seconds

    with (
        patch.object(
            pypi_provenance, "verify_index", side_effect=unavailable
        ) as verify,
        patch.object(pypi_provenance.time, "sleep", side_effect=advance) as sleep,
        patch.object(pypi_provenance.time, "monotonic", side_effect=lambda: clock[0]),
        pytest.raises(urllib.error.HTTPError) as raised,
    ):
        pypi_provenance.verify_with_propagation(
            "pypi", "v0.4.2", "a" * 40, Path("dist"), allow_missing=False
        )

    assert raised.value is unavailable
    assert verify.call_count == 12
    assert [call.args[0] for call in sleep.call_args_list] == expected_delays
    assert clock[0] == 600


def test_propagation_stops_after_bounded_attempts() -> None:
    unavailable = urllib.error.HTTPError(
        "https://pypi.org/pypi/hoimin/0.4.2/json", 404, "Not Found", Message(), None
    )
    with (
        patch.object(
            pypi_provenance, "verify_index", side_effect=unavailable
        ) as verify,
        patch.object(pypi_provenance.time, "sleep") as sleep,
        patch.object(pypi_provenance.time, "monotonic", return_value=0),
        pytest.raises(urllib.error.HTTPError) as raised,
    ):
        pypi_provenance.verify_with_propagation(
            "pypi", "v0.4.2", "a" * 40, Path("dist"), allow_missing=False
        )

    assert raised.value is unavailable
    assert verify.call_count == 61
    assert sleep.call_count == 60


def test_propagation_stops_when_request_time_consumes_budget() -> None:
    unavailable = urllib.error.HTTPError(
        "https://pypi.org/pypi/hoimin/0.4.2/json", 404, "Not Found", Message(), None
    )
    with (
        patch.object(
            pypi_provenance, "verify_index", side_effect=unavailable
        ) as verify,
        patch.object(pypi_provenance.time, "sleep") as sleep,
        patch.object(pypi_provenance.time, "monotonic", side_effect=[0, 601]),
        pytest.raises(urllib.error.HTTPError),
    ):
        pypi_provenance.verify_with_propagation(
            "pypi", "v0.4.2", "a" * 40, Path("dist"), allow_missing=False
        )

    assert verify.call_count == 1
    sleep.assert_not_called()


@pytest.mark.parametrize("status", [403, 429, 500, 502, 503])
def test_propagation_does_not_retry_other_http_errors(status: int) -> None:
    rejected = urllib.error.HTTPError(
        "https://pypi.org/", status, "rejected", Message(), None
    )
    with (
        patch.object(pypi_provenance, "verify_index", side_effect=rejected) as verify,
        patch.object(pypi_provenance.time, "sleep") as sleep,
        pytest.raises(urllib.error.HTTPError) as raised,
    ):
        pypi_provenance.verify_with_propagation(
            "pypi", "v0.4.2", "a" * 40, Path("dist"), allow_missing=False
        )

    assert raised.value is rejected
    verify.assert_called_once()
    sleep.assert_not_called()


def test_propagation_does_not_start_verification_at_expired_deadline() -> None:
    unavailable = urllib.error.HTTPError(
        "https://pypi.org/", 404, "Not Found", Message(), None
    )
    with (
        patch.object(
            pypi_provenance, "verify_index", side_effect=unavailable
        ) as verify,
        patch.object(pypi_provenance.time, "sleep") as sleep,
        patch.object(pypi_provenance.time, "monotonic", side_effect=[0, 599, 600]),
        pytest.raises(urllib.error.HTTPError) as raised,
    ):
        pypi_provenance.verify_with_propagation(
            "pypi", "v0.4.2", "a" * 40, Path("dist"), allow_missing=False
        )

    assert raised.value is unavailable
    verify.assert_called_once()
    sleep.assert_called_once_with(1)


def test_admitted_propagation_attempt_can_start_after_deadline() -> None:
    unavailable = urllib.error.HTTPError(
        "https://pypi.org/", 404, "Not Found", Message(), None
    )
    clock = [0.0]
    starts: list[float] = []

    def advance(seconds: float) -> None:
        clock[0] += seconds

    def monotonic() -> float:
        sampled = clock[0]
        if sampled == 10:
            # The wake check admits the retry before scheduling delays its call.
            clock[0] = 601.0
        return sampled

    def verify(*_args: object, **_kwargs: object) -> bool:
        starts.append(clock[0])
        if len(starts) == 1:
            raise unavailable
        return True

    with (
        patch.object(pypi_provenance, "verify_index", side_effect=verify),
        patch.object(pypi_provenance.time, "sleep", side_effect=advance) as sleep,
        patch.object(pypi_provenance.time, "monotonic", side_effect=monotonic),
    ):
        result = pypi_provenance.verify_with_propagation(
            "pypi", "v0.4.2", "a" * 40, Path("dist"), allow_missing=False
        )

    assert result is True
    assert starts == [0, 601]
    sleep.assert_called_once_with(10)


def test_propagation_does_not_retry_invalid_publication() -> None:
    with (
        patch.object(
            pypi_provenance, "verify_index", side_effect=ValueError("digest")
        ) as verify,
        patch.object(pypi_provenance.time, "sleep") as sleep,
        pytest.raises(ValueError, match="digest"),
    ):
        pypi_provenance.verify_with_propagation(
            "pypi", "v0.4.2", "a" * 40, Path("dist"), allow_missing=False
        )

    verify.assert_called_once()
    sleep.assert_not_called()


def test_inspection_remains_immediate_for_missing_release() -> None:
    with (
        patch.object(pypi_provenance, "verify_index", return_value=False) as verify,
        patch.object(pypi_provenance.time, "sleep") as sleep,
    ):
        result = pypi_provenance.verify_with_propagation(
            "pypi", "v0.4.2", "a" * 40, Path("dist"), allow_missing=True
        )

    assert result is False
    verify.assert_called_once_with(
        "pypi",
        "v0.4.2",
        "a" * 40,
        Path("dist"),
        allow_missing=True,
        expected_digests={},
    )
    sleep.assert_not_called()


def recorded_bundle() -> dict[str, object]:
    return object_mapping(
        json.loads((ROOT / "tests/fixtures/pypi-provenance-build.json").read_text())[
            "bundle"
        ]
    )


def attestation(predicate: str, name: str, digest: str) -> dict[str, object]:
    statement = {
        "_type": "https://in-toto.io/Statement/v1",
        "subject": [{"name": name, "digest": {"sha256": digest}}],
        "predicateType": predicate,
        "predicate": {},
    }
    return {
        "version": 1,
        "envelope": {
            "statement": base64.b64encode(json.dumps(statement).encode()).decode(),
            "signature": "ZmFrZQ==",
        },
        "verification_material": {},
    }


def build_attestation_bytes(
    name: str, payload: bytes, *, predicate: str = pypi_provenance.SLSA
) -> bytes:
    """Build a typed fixture envelope; callers substitute signature services."""
    value = Attestation.from_bundle(Bundle.from_json(json.dumps(recorded_bundle())))
    data = value.model_dump(mode="json")
    data["envelope"] = attestation(
        predicate, name, hashlib.sha256(payload).hexdigest()
    )["envelope"]
    return json.dumps(data).encode()


def test_accepts_one_build_and_one_publish_statement() -> None:
    statements = [
        attestation("https://slsa.dev/provenance/v1", "a.whl", "a" * 64),
        attestation("https://docs.pypi.org/attestations/publish/v1", "a.whl", "a" * 64),
    ]

    statement_types_result = pypi_provenance.statement_types(
        statements, "a.whl", "a" * 64
    )

    assert statement_types_result == {
        "https://slsa.dev/provenance/v1",
        "https://docs.pypi.org/attestations/publish/v1",
    }


def multiple_subject_attestation() -> dict[str, object]:
    statement = {"subject": [{"name": "a.whl", "digest": {"sha256": "a" * 64}}] * 2}
    value = attestation("https://slsa.dev/provenance/v1", "a.whl", "a" * 64)
    value["envelope"] = {
        "statement": base64.b64encode(json.dumps(statement).encode()).decode()
    }
    return value


@pytest.mark.parametrize(
    "corrupt",
    [
        pytest.param(
            lambda values: setitem(
                values,
                0,
                attestation("https://slsa.dev/provenance/v1", "a.whl", "b" * 64),
            ),
            id="digest",
        ),
        pytest.param(
            lambda values: setitem(
                values,
                0,
                attestation("https://slsa.dev/provenance/v1", "b.whl", "a" * 64),
            ),
            id="name",
        ),
        pytest.param(
            lambda values: setitem(values, 0, multiple_subject_attestation()),
            id="subjects",
        ),
        pytest.param(lambda values: setitem(values, 1, values[0]), id="duplicate"),
        pytest.param(lambda values: values.pop(), id="missing"),
        pytest.param(
            lambda values: setitem(
                values, 0, attestation("unknown", "a.whl", "a" * 64)
            ),
            id="unknown",
        ),
        pytest.param(
            lambda values: setitem(values[0], "envelope", {"statement": "!"}),
            id="encoding",
        ),
    ],
)
def test_rejects_invalid_index_statement_sets(
    corrupt: Callable[[list[dict[str, object]]], object],
) -> None:
    statements = [
        attestation("https://slsa.dev/provenance/v1", "a.whl", "a" * 64),
        attestation("https://docs.pypi.org/attestations/publish/v1", "a.whl", "a" * 64),
    ]
    corrupt(statements)

    with pytest.raises(ValueError, match=r"subject|attestation|base64"):
        pypi_provenance.statement_types(statements, "a.whl", "a" * 64)


@pytest.mark.parametrize(
    "records",
    [[], ["valid", "valid"], ["yanked"], ["changed"]],
    ids=["missing", "duplicate", "yanked", "digest-mismatch"],
)
def test_index_inventory_rejects_partial_or_changed_publication(
    records: list[str],
) -> None:
    digest = hashlib.sha256(b"wheel").hexdigest()
    record = {
        "filename": "a.whl",
        "digests": {"sha256": digest},
        "yanked": False,
    }
    variants = {
        "valid": record,
        "yanked": {**record, "yanked": True},
        "changed": {**record, "digests": {"sha256": "0" * 64}},
    }
    inventory: dict[str, object] = {"urls": [variants[name] for name in records]}

    with pytest.raises(ValueError, match="index"):
        pypi_provenance.check_inventory(inventory, {"a.whl": digest})


def test_index_inventory_accepts_matching_publication() -> None:
    digest = hashlib.sha256(b"wheel").hexdigest()
    record = {
        "filename": "a.whl",
        "digests": {"sha256": digest},
        "yanked": False,
    }

    pypi_provenance.check_inventory({"urls": [record]}, {"a.whl": digest})


def test_release_automates_test_index_before_production_with_opt_in() -> None:
    root = Path(__file__).resolve().parents[1]
    workflow = yaml.safe_load((root / ".github/workflows/release.yml").read_text())
    jobs = workflow["jobs"]

    assert "vars.PYPI_AUTO_PUBLISH == 'true'" in jobs["dispatch-pypi"]["if"]
    assert "publish" in jobs["dispatch-pypi"]["needs"]
    assert "github.event_name == 'workflow_dispatch'" in jobs["pypi-prepare"]["if"]
    assert "pull_request_target" not in jobs["pypi-prepare"]["if"]
    assert jobs["testpypi"]["needs"] == [
        "pypi-prepare",
        "testpypi-inspect",
        "testpypi-publish",
    ]
    assert "testpypi" in jobs["pypi-inspect"]["needs"]


@pytest.mark.parametrize("index", ["testpypi", "pypi"])
def test_pypi_upload_uses_protected_oidc_environment(index: str) -> None:
    root = Path(__file__).resolve().parents[1]
    workflow = yaml.safe_load((root / ".github/workflows/release.yml").read_text())

    jobs = workflow["jobs"]
    upload = jobs[index + "-publish"]

    assert "uses" not in upload
    assert upload["permissions"] == {"id-token": "write"}
    assert upload["environment"]["name"] == index
    download, verify, publish = upload["steps"]
    assert download["uses"].startswith("actions/download-artifact@")
    assert publish["uses"].startswith("pypa/gh-action-pypi-publish@")
    assert "run" not in download
    assert "run" not in publish
    inspection_steps = jobs[index + "-inspect"]["steps"]
    assert verify["run"] == next(
        step["run"]
        for step in inspection_steps
        if step.get("name") == "Verify and unpack prepared artifact"
    )
    invocation = verify["run"].splitlines()[0]
    assert invocation.endswith(" -I - <<'PYVERIFY'")


def test_real_github_aggregate_signature_is_valid_but_not_pypi_compatible() -> None:
    bundle = Bundle.from_json(json.dumps(recorded_bundle()))
    value = Attestation.from_bundle(bundle)

    statement = pypi_provenance.statement_of(value.model_dump(mode="json"))
    subjects = statement["subject"]

    assert isinstance(subjects, list)

    subject = object_mapping(
        next(
            item
            for item in subjects
            if object_mapping(item)["name"] == "hoimin-0.3.5-py3-none-win_amd64.whl"
        )
    )

    digest = str(object_mapping(subject["digest"])["sha256"])

    # Verification reaches the subject-count check only after authenticating
    # the real GitHub certificate, DSSE signature and transparency entry.
    with pytest.raises(VerificationError, match="too many subjects"):
        value.verify(
            GitHubPublisher(repository="HayaoSuzuki/hoimin", workflow="release.yml"),
            Distribution(name=str(subject["name"]), digest=digest),
            offline=True,
        )


def downloaded_proof_lines() -> list[str]:
    return (
        (ROOT / "tests/fixtures/pypi-provenance-download.jsonl")
        .read_text(encoding="utf-8")
        .splitlines()
    )


def proof_subject_count(line: str) -> int:
    envelope = json.loads(line)["dsseEnvelope"]
    return len(json.loads(base64.b64decode(envelope["payload"]))["subject"])


def test_real_cli_download_contains_aggregate_and_individual_proof() -> None:
    lines = downloaded_proof_lines()

    counts = [proof_subject_count(line) for line in lines]

    assert sorted(counts) == [1, 13]


@pytest.mark.parametrize(
    ("line", "expected_subjects"),
    list(zip(downloaded_proof_lines(), [1, 13], strict=True)),
    ids=["individual-wheel", "aggregate-release"],
)
def test_downloaded_bundle_retains_typed_subjects(
    line: str, expected_subjects: int
) -> None:
    bundle = Bundle.from_json(line)

    value = Attestation.from_bundle(bundle)
    statement = pypi_provenance.statement_of(value.model_dump(mode="json"))

    assert isinstance(statement["subject"], list)
    assert len(statement["subject"]) == expected_subjects


@pytest.mark.parametrize(
    "line",
    [line for line in downloaded_proof_lines() if proof_subject_count(line) == 1],
    ids=["individual-wheel"],
)
@pytest.mark.parametrize(
    "identity",
    [
        GitHubPublisher(repository="HayaoSuzuki/hoimin", workflow="release.yml"),
        policy.OIDCSourceRepositoryDigest("c9f92eb721d8a858a2f55643a5c72723763174dd"),
    ],
    ids=["workflow-publisher", "source-revision"],
)
def test_real_cli_download_contains_individually_verifiable_wheel_proof(
    line: str, identity: GitHubPublisher | policy.OIDCSourceRepositoryDigest
) -> None:
    value = Attestation.from_bundle(Bundle.from_json(line))

    statement = pypi_provenance.statement_of(value.model_dump(mode="json"))
    subjects = statement["subject"]

    assert isinstance(subjects, list)
    subject = object_mapping(subjects[0])
    distribution = Distribution(
        name=str(subject["name"]),
        digest=str(object_mapping(subject["digest"])["sha256"]),
    )
    envelope = object_mapping(json.loads(line)["dsseEnvelope"])
    expected_statement = base64.b64decode(str(envelope["payload"]))

    predicate, _ = value.verify(identity, distribution, offline=True)

    assert predicate == "https://slsa.dev/provenance/v1"
    assert value.envelope.statement == expected_statement


def test_real_signature_rejects_corruption() -> None:
    raw = recorded_bundle()
    envelope = object_mapping(raw["dsseEnvelope"])
    signatures = envelope["signatures"]

    assert isinstance(signatures, list)
    signature = object_mapping(signatures[0])
    signature["sig"] = base64.b64encode(b"invalid signature").decode()
    envelope["signatures"] = [signature]
    raw["dsseEnvelope"] = envelope
    value = Attestation.from_bundle(Bundle.from_json(json.dumps(raw)))

    with pytest.raises(VerificationError, match="Verification failed"):
        value.verify(
            GitHubPublisher(repository="HayaoSuzuki/hoimin", workflow="release.yml"),
            Distribution(name="hoimin-0.3.5-py3-none-win_amd64.whl", digest="a" * 64),
            offline=True,
        )


@pytest.mark.parametrize(
    "publisher",
    [
        pytest.param(
            GitHubPublisher(repository="actions/attest", workflow="release.yml"),
            id="repository",
        ),
        pytest.param(
            GitHubPublisher(
                repository="HayaoSuzuki/hoimin", workflow="publish-pypi.yml"
            ),
            id="workflow",
        ),
        pytest.param(policy.OIDCSourceRepositoryDigest("0" * 40), id="source"),
    ],
)
def test_real_signature_rejects_wrong_identity(
    publisher: GitHubPublisher | policy.OIDCSourceRepositoryDigest,
) -> None:
    value = Attestation.from_bundle(Bundle.from_json(json.dumps(recorded_bundle())))

    with pytest.raises(VerificationError, match="Verification failed"):
        value.verify(
            publisher,
            Distribution(name="hoimin-0.3.5-py3-none-win_amd64.whl", digest="a" * 64),
            offline=True,
        )


@pytest.fixture
def unavailable_index(mocker: MockerFixture) -> Callable[[int], None]:
    original_fetch_json_spec = fetch_json_spec

    def install(status: int) -> None:
        def unavailable(_url: str) -> dict[str, object]:
            url = "https://pypi.org/"
            message = "fixture"
            raise urllib.error.HTTPError(url, status, message, Message(), None)

        mocker.patch.object(
            pypi_provenance,
            "fetch_json",
            create_autospec(original_fetch_json_spec, side_effect=unavailable),
        )

    return install


def test_inspection_404_means_not_published(
    tmp_path: Path, unavailable_index: Callable[[int], None]
) -> None:
    unavailable_index(404)

    result = pypi_provenance.verify_index(
        "pypi", "v1.2.3", "a" * 40, tmp_path, allow_missing=True
    )

    assert result is False


def test_inspection_rejects_visible_prefix_of_a_release(tmp_path: Path) -> None:
    wheel_bytes = b"wheel"
    for index, _ in enumerate(PLATFORMS):
        (tmp_path / f"package-{index}.whl").write_bytes(wheel_bytes)
    partial_index = {
        "urls": [
            {
                "filename": "package-0.whl",
                "digests": {"sha256": hashlib.sha256(wheel_bytes).hexdigest()},
                "yanked": False,
            }
        ]
    }
    with (
        patch.object(pypi_provenance, "fetch_json", return_value=partial_index),
        pytest.raises(ValueError, match="Partial or mismatching index publication"),
    ):
        pypi_provenance.verify_index(
            "pypi", "v1.2.3", "a" * 40, tmp_path, allow_missing=True
        )


@pytest.mark.parametrize("status", [403, 500])
def test_inspection_propagates_http_errors(
    tmp_path: Path, unavailable_index: Callable[[int], None], status: int
) -> None:
    unavailable_index(status)

    with pytest.raises(urllib.error.HTTPError):
        pypi_provenance.verify_index(
            "pypi", "v1.2.3", "a" * 40, tmp_path, allow_missing=True
        )


@pytest.mark.parametrize("status", [404, 403, 500])
def test_required_index_propagates_http_errors(
    tmp_path: Path, unavailable_index: Callable[[int], None], status: int
) -> None:
    for index, _ in enumerate(PLATFORMS):
        (tmp_path / f"package-{index}.whl").write_bytes(b"wheel")
    unavailable_index(status)

    with pytest.raises(urllib.error.HTTPError):
        pypi_provenance.verify_index("pypi", "v1.2.3", "a" * 40, tmp_path)


@pytest.mark.parametrize("allow_missing", [True, False], ids=["inspect", "verify"])
def test_provenance_404_refuses_inspection_and_retries_verification(
    tmp_path: Path, *, allow_missing: bool
) -> None:
    data = b"wheel"
    records = []
    for index, _ in enumerate(PLATFORMS):
        wheel = tmp_path / f"package-{index}.whl"
        wheel.write_bytes(data)
        records.append(
            {
                "filename": wheel.name,
                "url": f"https://files.pythonhosted.org/packages/{wheel.name}",
                "digests": {"sha256": hashlib.sha256(data).hexdigest()},
                "yanked": False,
            }
        )
    unavailable = urllib.error.HTTPError(
        "https://pypi.org/integrity/hoimin/1.2.3/wheel/provenance",
        404,
        "Not Found",
        Message(),
        None,
    )
    denied = urllib.error.HTTPError(
        "https://pypi.org/pypi/hoimin/1.2.3/json", 403, "Denied", Message(), None
    )
    with (
        patch.object(
            pypi_provenance,
            "fetch_json",
            side_effect=[{"urls": records}, unavailable, denied],
        ) as fetch,
        patch.object(
            pypi_provenance.urllib.request, "urlopen", return_value=io.BytesIO(data)
        ),
        patch.object(pypi_provenance.time, "sleep") as sleep,
        patch.object(pypi_provenance.time, "monotonic", return_value=0),
        pytest.raises(urllib.error.HTTPError) as raised,
    ):
        pypi_provenance.verify_with_propagation(
            "pypi", "v1.2.3", "a" * 40, tmp_path, allow_missing=allow_missing
        )

    assert fetch.call_args_list[1].args[0].endswith("/provenance")
    if allow_missing:
        assert raised.value is unavailable
        assert fetch.call_count == 2
        sleep.assert_not_called()
    else:
        assert raised.value is denied
        assert fetch.call_count == 3
        sleep.assert_called_once_with(10)


@pytest.mark.parametrize("commit", ["main", "-x", "a" * 39, "a" * 41])
def test_build_verification_rejects_unpinned_source(
    tmp_path: Path, commit: str
) -> None:
    with pytest.raises(ValueError, match="full release commit SHA"):
        pypi_provenance.verify_build(
            tmp_path / "a.whl", tmp_path / "bundle.json", commit
        )


def test_build_verification_binds_github_attestation_command(
    tmp_path: Path, mocker: MockerFixture
) -> None:
    wheel = tmp_path / "a.whl"
    bundle = tmp_path / "bundle.json"
    runner = create_autospec(pypi_provenance.run_gh)
    mocker.patch.object(pypi_provenance, "run_gh", runner)

    pypi_provenance.verify_build(wheel, bundle, "a" * 40)

    runner.assert_called_once_with(
        [
            "attestation",
            "verify",
            str(wheel.resolve()),
            "--bundle",
            str(bundle.resolve()),
            "--repo",
            "HayaoSuzuki/hoimin",
            "--signer-workflow",
            "HayaoSuzuki/hoimin/.github/workflows/release.yml",
            "--source-digest",
            "a" * 40,
            "--signer-digest",
            "a" * 40,
            "--deny-self-hosted-runners",
            "--predicate-type",
            "https://slsa.dev/provenance/v1",
        ]
    )


def reject_signature(arguments: list[str]) -> None:
    raise subprocess.CalledProcessError(1, arguments)


def accept_signature(_arguments: list[str]) -> None:
    pass


def downloaded_bundle_lines(raw: dict[str, object], mode: str) -> str:
    if mode in {"ascending", "descending", "late-invalid"}:
        envelope = object_mapping(raw["dsseEnvelope"])
        signatures = envelope["signatures"]
        assert isinstance(signatures, list)
        signature = object_mapping(signatures[0])
        order = ["Wg==", "QQ=="] if mode == "descending" else ["QQ==", "Wg=="]
        lines = []
        for encoded in order:
            envelope["signatures"] = [{**signature, "sig": encoded}, *signatures[1:]]
            lines.append(json.dumps({**raw, "dsseEnvelope": envelope}))
        return "\n".join(lines) + "\n"
    line = json.dumps(raw) + "\n"
    prefix = {"aggregate": json.dumps(recorded_bundle()) + "\n"}.get(mode, "")
    return (prefix + line) * {"duplicate": 2}.get(mode, 1)


@pytest.fixture
def stage_environment(
    request: pytest.FixtureRequest, mocker: MockerFixture, tmp_path: Path
) -> tuple[Path, Path, dict[str, bytes]]:
    original_run_gh_spec = pypi_provenance.run_gh
    original_verify_spec = Attestation.verify
    assert isinstance(request.param, str)
    mode = request.param
    # Only GitHub/TUF signature services are doubled here. The recorded bundle
    # converter, wheel validator, policy arguments and staged bytes are real.
    assets = tmp_path / "assets"
    assets.mkdir()
    for platform in PLATFORMS:
        write_wheel(assets / f"hoimin-1.2.3-py3-none-{platform}.whl")
    write_checksums(assets)
    original_digests = (
        {wheel.name: pypi_provenance.sha256(wheel) for wheel in assets.glob("*.whl")}
        if mode == "original-digest"
        else {}
    )
    release_json = tmp_path / "release.json"
    release_json.write_text(
        json.dumps({"tagName": "v1.2.3", "isDraft": False, "isPrerelease": False})
    )
    source_statements: dict[str, bytes] = {}

    def verify(arguments: list[str], *, cwd: Path | None = None) -> None:
        assert cwd is None
        wheel = Path(arguments[2])
        expected = {
            "--repo": "HayaoSuzuki/hoimin",
            "--signer-workflow": "HayaoSuzuki/hoimin/.github/workflows/release.yml",
            "--source-digest": "a" * 40,
            "--signer-digest": "a" * 40,
            "--predicate-type": "https://slsa.dev/provenance/v1",
        }
        assert all(
            arguments[arguments.index(key) + 1] == value
            for key, value in expected.items()
        )
        assert "--deny-self-hosted-runners" in arguments
        verified_bundle = Bundle.from_json(
            Path(arguments[arguments.index("--bundle") + 1]).read_text(encoding="utf-8")
        )
        envelope = Attestation.from_bundle(verified_bundle).envelope
        assert envelope.statement == source_statements[wheel.name]
        if mode == "signature-race":
            mark_staging_destination(tmp_path / "dist")
            reject_signature(arguments)
        if mode == "late-invalid" and envelope.signature == b"Z":
            reject_signature(arguments)
        {"signature": reject_signature}.get(mode, accept_signature)(arguments)

    def download_bundle(arguments: list[str], *, cwd: Path | None = None) -> None:
        wheel = Path(arguments[2])
        assert cwd is not None
        raw = copy.deepcopy(recorded_bundle())

        envelope = object_mapping(raw["dsseEnvelope"])

        statement = object_mapping(
            json.loads(base64.b64decode(str(envelope["payload"])))
        )

        statement["subject"] = [
            {
                "name": wheel.name,
                "digest": {
                    "sha256": {"digest": lambda _wheel: "0" * 64}.get(
                        mode,
                        lambda path: (
                            original_digests.get(path.name)
                            or pypi_provenance.sha256(path)
                        ),
                    )(wheel)
                },
            }
        ]
        payload = json.dumps(statement).encode()
        envelope["payload"] = base64.b64encode(payload).decode()
        raw["dsseEnvelope"] = envelope
        source_statements[wheel.name] = payload
        # gh attestation download writes bare Sigstore bundles, unlike the API.
        (cwd / "download.jsonl").write_text(downloaded_bundle_lines(raw, mode))

    def missing_download(_arguments: list[str], *, cwd: Path | None = None) -> None:
        pass

    def github(arguments: list[str], *, cwd: Path | None = None) -> None:
        handlers = {
            ("attestation", "verify"): verify,
            ("attestation", "download"): {"missing": missing_download}.get(
                mode, download_bundle
            ),
        }
        handlers[arguments[0], arguments[1]](arguments, cwd=cwd)

    def authenticated(
        _self: Attestation, _publisher: GitHubPublisher, _dist: Distribution
    ) -> tuple[str, None]:
        return "https://slsa.dev/provenance/v1", None

    mocker.patch.object(
        pypi_provenance,
        "run_gh",
        create_autospec(original_run_gh_spec, side_effect=github),
    )
    mocker.patch.object(
        Attestation,
        "verify",
        create_autospec(original_verify_spec, side_effect=authenticated),
    )
    return assets, release_json, source_statements


@pytest.mark.parametrize(
    "stage_environment",
    ["missing", "digest", "signature", "late-invalid"],
    indirect=True,
)
def test_stage_verification_failure_leaves_destination_absent(
    tmp_path: Path, stage_environment: tuple[Path, Path, dict[str, bytes]]
) -> None:
    assets, release_json, _source_statements = stage_environment
    output = tmp_path / "dist"

    with pytest.raises(
        (ValueError, subprocess.CalledProcessError), match=r"attestation|non-zero"
    ):
        pypi_provenance.stage("v1.2.3", "a" * 40, assets, release_json, output)

    assert not output.exists()


@pytest.mark.parametrize(
    ("stage_environment", "mutation"),
    [
        pytest.param("valid", "none", id="unchanged-wheel"),
        pytest.param("original-digest", "wheel", id="original-attestation"),
        pytest.param("valid", "wheel", id="replacement-attestation"),
        pytest.param("valid", "wheel_and_manifest", id="replacement-manifest"),
    ],
    indirect=["stage_environment"],
)
def test_stage_checks_copied_wheel_against_available_attestation(
    tmp_path: Path,
    stage_environment: tuple[Path, Path, dict[str, bytes]],
    *,
    mutation: Literal["none", "wheel", "wheel_and_manifest"],
) -> None:
    assets, release_json, statements = stage_environment
    wheels = sorted(assets.glob("*.whl"))
    updated = wheels[-1]
    original = updated.read_bytes()
    manifest = assets / "SHA256SUMS"
    original_manifest = manifest.read_bytes()
    output = tmp_path / "dist"
    copyfile = pypi_release.copy_draft_file

    def copy_updated_wheel(source: Path, destination: Path, *, receipt: bytes) -> None:
        if source == updated and mutation != "none":
            with zipfile.ZipFile(source, "a") as archive:
                archive.comment = b"Local copy from a different build"
            if mutation == "wheel_and_manifest":
                write_checksums(assets)
        copyfile(source, destination, receipt=receipt)

    changed_source = mutation != "none"
    with (
        patch.object(pypi_release, "copy_draft_file", side_effect=copy_updated_wheel),
        pytest.raises(ValueError, match=r"^staged wheel checksum mismatch:")
        if changed_source
        else nullcontext(),
    ):
        pypi_provenance.stage("v1.2.3", "a" * 40, assets, release_json, output)

    changed = updated.read_bytes()
    assert (changed != original) == (mutation != "none")
    original_row = f"{hashlib.sha256(original).hexdigest()}  {updated.name}".encode()
    assert original_row in original_manifest.splitlines()
    present_manifest = manifest.read_bytes()
    if mutation == "wheel_and_manifest":
        new_row = f"{hashlib.sha256(changed).hexdigest()}  {updated.name}".encode()
        assert present_manifest == original_manifest.replace(original_row, new_row)
    else:
        assert present_manifest == original_manifest
    assert set(statements) == (
        set() if changed_source else {wheel.name for wheel in wheels}
    )
    if changed_source:
        assert not output.exists()
        return

    assert len(list(output.iterdir())) == 6
    staged = output / updated.name
    assert staged.read_bytes() == changed
    sidecar = staged.with_suffix(".whl.slsa.attestation")
    attestation = Attestation.model_validate_json(sidecar.read_text(encoding="utf-8"))
    assert attestation.envelope.statement == statements[updated.name]
    statement = json.loads(attestation.envelope.statement)
    assert statement["subject"] == [
        {
            "name": updated.name,
            "digest": {"sha256": hashlib.sha256(changed).hexdigest()},
        }
    ]


def staging_cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/build-attestation-staging.jsonl"
    cases = []
    for line in corpus.read_text().splitlines():
        case = object_mapping(json.loads(line))
        if "file_access" in case:
            continue
        mode = "signature-race" if case["claim"] == "occupied" else "signature"
        cases.append(
            pytest.param(
                "valid" if case["verified"] else mode, case, id=str(case["id"])
            )
        )
    return cases


def attestation_file_access_cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/build-attestation-staging.jsonl"
    return [
        pytest.param(case, id=str(case["id"]))
        for line in corpus.read_text().splitlines()
        if (case := object_mapping(json.loads(line))).get("file_access") is True
    ]


@pytest.mark.parametrize("case", attestation_file_access_cases())
def test_attestation_file_access_matches_lean(
    tmp_path: Path, case: dict[str, object]
) -> None:
    assert case["schema"] == 1
    event = str(case["id"])
    if event.endswith("_fifo") and not hasattr(os, "mkfifo"):
        pytest.skip("named pipes require mkfifo")
    if event == "draft_relinked_before_attributes" and os.name == "nt":
        pytest.skip("replacing the open draft requires POSIX file handles")
    script = """\
import builtins
import json
import os
import shutil
import sys
from contextlib import ExitStack
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from tools import pypi_provenance as provenance, pypi_staging
from tools.release_file import NonRegularReleaseFileError

sys.path.insert(0, str(Path.cwd() / "tests"))
from test_pypi_provenance import stage_environment

root, event = Path(sys.argv[1]), sys.argv[2]
output = root / "dist"
stage = pypi_staging.stage_path(output)
draft = stage / pypi_staging.DRAFT
peer = root / "peer"
original_peer = b"unrelated bytes"
peer.write_bytes(original_peer)
copy_source = None
foreign = None
swapped = {}
copy_files = provenance._copy_attested_files
read_file, path_open = builtins.open, Path.open
copy_file_contents = shutil.copyfileobj
prepare, sha256 = provenance.prepare_wheels, provenance.sha256
layout, verify = provenance.check_upload_layout, provenance._verify_staged_build

def replace_with_fifo(path):
    swapped[path] = path.read_bytes()
    path.unlink()
    os.mkfifo(path)

def copy_draft(source, destination, approved, *, receipt):
    global copy_source, foreign
    assert destination == draft
    copy_source = sorted(source.glob("*.whl"))[0]
    if event == "occupied_draft":
        foreign = destination / copy_source.name
        os.link(peer, foreign)
    try:
        return copy_files(source, destination, approved, receipt=receipt)
    finally:
        copy_source = None

def open_during_copy(file, mode="r", *args, **kwargs):
    if (
        event == "copy_source_fifo" and copy_source is not None and mode == "rb"
        and isinstance(file, (os.PathLike, str)) and Path(file) == copy_source
    ):
        replace_with_fifo(copy_source)
    return read_file(file, mode, *args, **kwargs)

def copy_then_relink(source, target, *args, **kwargs):
    global foreign
    copy_file_contents(source, target, *args, **kwargs)
    if (
        event == "draft_relinked_before_attributes" and copy_source is not None
        and Path(target.name) == draft / copy_source.name
    ):
        target.flush()
        foreign = Path(target.name)
        foreign.unlink()
        os.link(peer, foreign)

def open_selected_bundle(path, mode="r", *args, **kwargs):
    if (
        event == "occupied_selected_bundle"
        and path.name.startswith("selected-bundle")
        and mode in {"x", "w"}
        and not path.exists()
    ):
        os.link(peer, path)
    return path_open(path, mode, *args, **kwargs)

def prepare_with_occupied_sidecar(tag, state, assets, destination, **kwargs):
    digests = prepare(tag, state, assets, destination, **kwargs)
    if event == "occupied_sidecar":
        os.link(peer, destination / (next(iter(digests)) + ".slsa.attestation"))
    return digests

def hash_then_link(path):
    global foreign
    digest = sha256(path)
    if (
        event == "linked_draft_readback" and path.parent == draft
        and foreign is None and path.suffix == ".whl"
    ):
        foreign = path
        # Same bytes and regular-file type, but another owner holds a link.
        path.unlink()
        os.link(assets / path.name, path)
    return digest

def check_then_replace(tag, directory):
    wheels = layout(tag, directory)
    if event == "upload_sidecar_fifo":
        replace_with_fifo(wheels[0].with_suffix(".whl.slsa.attestation"))
    if event == "upload_wheel_fifo":
        replace_with_fifo(wheels[0])
    return wheels

def verify_with_occupied_bundle(wheel, bundle, commit, publisher):
    if event == "upload_occupied_bundle" and not bundle.exists():
        os.link(peer, bundle)
    verify(wheel, bundle, commit, publisher)

with ExitStack() as fixture:
    def fixture_patch(*args, **kwargs):
        return fixture.enter_context(patch.object(*args, **kwargs))

    mocker = SimpleNamespace(patch=SimpleNamespace(object=fixture_patch))
    assets, state, _ = stage_environment.__wrapped__(
        SimpleNamespace(param="valid"), mocker, root
    )
    original_gh = provenance.run_gh
    stage_arguments = "v1.2.3", "a" * 40, assets, state, output
    verify_arguments = "v1.2.3", "a" * 40, output
    if event == "draft_relinked_before_attributes":
        wheel = sorted(assets.glob("*.whl"))[0]
        original_peer = wheel.read_bytes()
        peer.write_bytes(original_peer)
        peer.chmod(0o700)
        os.utime(peer, ns=(1_000_000_000, 1_000_000_000))
    original_peer_info = peer.stat()
    verifying = event.startswith("upload_")
    if verifying:
        provenance.stage(*stage_arguments)
        original_output = {path.name: path.read_bytes() for path in output.iterdir()}

    def github_then_replace(arguments, *, cwd=None):
        original_gh(arguments, cwd=cwd)
        if event == "downloaded_bundle_fifo" and arguments[1] == "download":
            bundle, = cwd.glob("*.jsonl")
            replace_with_fifo(bundle)
        if event == "verified_wheel_fifo" and arguments[1] == "verify":
            replace_with_fifo(Path(arguments[2]))

    with (
        patch.object(provenance, "run_gh", github_then_replace),
        patch.object(provenance, "_copy_attested_files", copy_draft),
        patch.object(shutil, "copyfileobj", copy_then_relink),
        patch.object(builtins, "open", open_during_copy),
        patch.object(Path, "open", open_selected_bundle),
        patch.object(provenance, "prepare_wheels", prepare_with_occupied_sidecar),
        patch.object(provenance, "sha256", hash_then_link),
        patch.object(provenance, "check_upload_layout", check_then_replace),
        patch.object(provenance, "_verify_staged_build", verify_with_occupied_bundle),
    ):
        try:
            if verifying:
                provenance.verify_upload_artifact(*verify_arguments)
            else:
                provenance.stage(*stage_arguments)
        except (ValueError, FileExistsError, shutil.Error) as error:
            cause = error.__cause__ or error.__context__ or error
            if event.endswith("_fifo"):
                assert isinstance(cause, NonRegularReleaseFileError), (error, cause)
            elif event in {"linked_draft_readback", "draft_relinked_before_attributes"}:
                assert str(error).startswith("unexpected PyPI staging entry"), error
            else:
                assert isinstance(cause, (FileExistsError, shutil.Error)), cause
            accepted = False
        else:
            accepted = True

    peer_info = peer.stat()
    observation = {
        "accepted": accepted,
        "published": output.is_dir(),
        "stage_retained": stage.exists(),
        "waiting": False,
        "peer_changed": (
            peer.read_bytes() != original_peer
            or peer_info.st_mode != original_peer_info.st_mode
            or peer_info.st_mtime_ns != original_peer_info.st_mtime_ns
        ),
        "retry_needs_repair": False,
    }
    if verifying:
        for path, contents in swapped.items():
            assert path.is_fifo()
            path.unlink()
            path.write_bytes(contents)
        observed_output = {path.name: path.read_bytes() for path in output.iterdir()}
        assert observed_output == original_output
    elif stage.exists():
        original_owner = (
            assets / foreign.name if event == "linked_draft_readback" else peer
        )
        assert foreign.samefile(original_owner)
        try:
            provenance.stage(*stage_arguments)
        except ValueError as error:
            assert str(error).startswith("unexpected PyPI staging entry"), error
            observation["retry_needs_repair"] = True
        assert not output.exists()
        assert foreign.samefile(original_owner)
        foreign.unlink()
    if not output.exists():
        provenance.stage(*stage_arguments)
    provenance.verify_upload_artifact(*verify_arguments)
    assert {path.name: path.read_bytes() for path in output.glob("*.whl")} == {
        path.name: path.read_bytes() for path in assets.glob("*.whl")
    }
    print(json.dumps(observation))
"""
    result = subprocess.run(  # noqa: S603 -- Fixed script and fixture paths.
        [sys.executable, "-c", script, str(tmp_path), event],
        cwd=ROOT,
        capture_output=True,
        text=True,
        check=False,
        timeout=8,
    )
    assert result.returncode == 0, result.stderr
    assert json.loads(result.stdout) == case["expected"]


def mark_staging_destination(output: Path) -> None:
    output.mkdir()
    (output / "other-owner").write_bytes(b"other run")


@pytest.mark.skipif(os.name == "nt", reason="replacing an open draft requires POSIX")
@pytest.mark.parametrize("stage_environment", ["valid"], indirect=True)
def test_stage_preserves_directory_replacement_after_last_copy(
    tmp_path: Path,
    stage_environment: tuple[Path, Path, dict[str, bytes]],
) -> None:
    assets, release_json, _ = stage_environment
    output = tmp_path / "dist"
    stage_path = pypi_staging.stage_path(output)
    draft = stage_path / pypi_staging.DRAFT
    saved = tmp_path / "saved"
    peer = tmp_path / "peer"
    peer.mkdir(mode=0o700)
    marker = peer / "other-owner"
    marker.write_bytes(b"foreign files")
    os.utime(peer, ns=(1_000_000_000, 1_000_000_000))
    original = peer.stat()
    copy = shutil.copyfileobj
    copies = 0

    def copy_then_replace(
        source: io.BufferedReader, target: io.BufferedWriter, length: int = 0
    ) -> None:
        nonlocal copies
        copy(source, target, length)
        if Path(target.name).parent == draft:
            copies += 1
            if copies == len(PLATFORMS) * 2:
                draft.rename(saved)
                draft.symlink_to(peer, target_is_directory=True)

    with (
        patch.object(shutil, "copyfileobj", side_effect=copy_then_replace),
        pytest.raises(ValueError, match="expected a regular PyPI draft directory"),
    ):
        pypi_provenance.stage("v1.2.3", "a" * 40, assets, release_json, output)

    assert copies == len(PLATFORMS) * 2
    assert not os.path.lexists(output)
    assert draft.is_symlink()
    assert draft.samefile(peer)
    assert set(peer.iterdir()) == {marker}
    assert marker.read_bytes() == b"foreign files"
    assert peer.stat().st_mode == original.st_mode
    assert peer.stat().st_mtime_ns == original.st_mtime_ns
    assert len(list(saved.iterdir())) == len(PLATFORMS) * 2


@pytest.mark.parametrize("stage_environment", ["valid"], indirect=True)
@pytest.mark.parametrize("case", directory_boundary_cases("publish_sidecar"))
def test_stage_rechecks_published_attestation_bytes(
    tmp_path: Path,
    stage_environment: tuple[Path, Path, dict[str, bytes]],
    monkeypatch: pytest.MonkeyPatch,
    case: BoundaryCase,
) -> None:
    assets, release_json, _ = stage_environment
    output = tmp_path / "dist"
    install = pypi_release._install_new_directory  # noqa: SLF001 -- Replace bytes after installation.
    changed: list[tuple[Path, bytes]] = []

    def install_then_change(
        source: Path,
        target: Path,
        *,
        expected_source: os.stat_result,
        expected_stage: os.stat_result,
        parent_fd: int | None,
    ) -> None:
        install(
            source,
            target,
            expected_source=expected_source,
            expected_stage=expected_stage,
            parent_fd=parent_fd,
        )
        if target == output:
            bundle = min(target.glob("*.attestation"))
            data = bundle.read_bytes()
            bundle.write_bytes(b"(" + data[1:])
            changed.append((bundle, data))

    monkeypatch.setattr(pypi_release, "_install_new_directory", install_then_change)
    assert not case["expected"]["accepted"]
    with pytest.raises(ValueError, match="published PyPI checksum"):
        pypi_provenance.stage("v1.2.3", "a" * 40, assets, release_json, output)

    ((bundle, original),) = changed
    assert output.exists() is case["expected"]["occupied"]
    assert bundle.read_bytes() != original
    assert not pypi_staging.stage_path(output).exists()


@pytest.mark.skipif(os.name == "nt", reason="replacing an open input requires POSIX")
def test_attested_copy_uses_open_source_attributes(tmp_path: Path) -> None:
    source = tmp_path / "source.whl"
    output = tmp_path / "output"
    source.write_bytes(b"original wheel")
    approved = {"target.whl": hashlib.sha256(b"original wheel").hexdigest()}
    source.chmod(0o640)
    os.utime(source, ns=(1_000_000_000, 1_000_000_000))
    expected = source.stat()
    copy_file_contents = shutil.copyfileobj

    def copy_then_replace(
        incoming: io.BufferedReader, outgoing: io.BufferedWriter
    ) -> None:
        copy_file_contents(incoming, outgoing)
        source.unlink()
        source.write_bytes(b"another wheel")
        source.chmod(0o700)

    with (
        patch.object(shutil, "copyfileobj", side_effect=copy_then_replace),
        pypi_release.new_staging_output(output, approved=approved) as (draft, receipt),
    ):
        pypi_provenance._copy_attested_file(  # noqa: SLF001 -- Inject immediately before file metadata.
            source, draft / "target.whl", receipt=receipt
        )

    target = output / "target.whl"
    assert source.read_bytes() == b"another wheel"
    assert target.read_bytes() == b"original wheel"
    assert stat.S_IMODE(target.stat().st_mode) == stat.S_IMODE(expected.st_mode)
    assert target.stat().st_mtime_ns == expected.st_mtime_ns


def copy_staging_entry(
    src: Path, dst: Path, fault: object, copy_file: Callable[[Path, Path], None]
) -> None:
    if fault == "copied":
        copy_file(src, dst)
        return
    msg = "fixture file copy"
    if fault == "failed_with_prefix":
        dst.write_bytes(src.read_bytes()[:1])
    elif fault == "failed_after_bytes":
        with patch.object(os, "fchmod", autospec=True, side_effect=OSError(msg)):
            copy_file(src, dst)
        return
    else:
        assert fault == "failed_before_write"
    raise OSError(msg)


def install_staging_copy_faults(
    output: Path,
    case: dict[str, object],
    mocker: MockerFixture,
) -> dict[str, bytes]:
    source: dict[str, bytes] = {}
    transfers = case["transfers"]
    assert isinstance(transfers, list)
    copy_files = pypi_provenance._copy_attested_files  # noqa: SLF001 -- Replay before final validation.
    copy_file = pypi_provenance._copy_attested_file  # noqa: SLF001 -- Retain the real file transfer.
    require_unused_output = pypi_release._require_unused_output  # noqa: SLF001 -- Replay destination admission.

    def claim(path: Path, *, parent_fd: int | None = None) -> None:
        if path == output and case["verified"]:
            if case["claim"] == "denied":
                msg = "fixture destination denied"
                raise PermissionError(msg)
            if case["claim"] == "occupied" and not path.exists():
                mark_staging_destination(path)
        require_unused_output(path, parent_fd=parent_fd)

    def copy_out(
        src: Path, dst: Path, approved: dict[str, str], *, receipt: bytes
    ) -> None:
        def copy_entry(src: Path, dst: Path, *, receipt: bytes) -> None:
            fault = transfers[len(source)]
            source[src.name] = src.read_bytes()
            copy_staging_entry(src, dst, fault, partial(copy_file, receipt=receipt))

        assert dst.parent.parent == output.parent
        assert not output.exists()
        assert dst.is_dir()
        with patch.object(
            pypi_provenance, "_copy_attested_file", side_effect=copy_entry
        ):
            copy_files(src, dst, approved, receipt=receipt)
        if not case["draft_verified"]:
            entry = next(dst.glob("*.attestation"))
            entry.write_bytes(b"changed after copying")

    if case["occupied_at_check"]:
        mark_staging_destination(output)
    mocker.patch.object(
        pypi_release, "_require_unused_output", autospec=True, side_effect=claim
    )
    mocker.patch.object(
        pypi_provenance, "_copy_attested_files", autospec=True, side_effect=copy_out
    )
    return source


def install_staging_discard_fault(output: Path, mocker: MockerFixture) -> None:
    def route_discard(
        draft: Path, _names: tuple[str, ...], **_options: object
    ) -> object:
        # The download workspace and its inner wheel preparation still clean up.
        if draft.parent.parent == output.parent and draft.name == "draft":
            msg = "fixture output cleanup denied"
            raise PermissionError(msg)
        return DEFAULT

    mocker.patch.object(
        release_staging,
        "clear_staged_files",
        wraps=release_staging.clear_staged_files,
        side_effect=route_discard,
    )


def install_staging_cleanup_fault(mocker: MockerFixture) -> None:
    temporary_directory = tempfile.TemporaryDirectory

    @contextmanager
    def temp_root(*, prefix: str) -> Generator[str]:
        try:
            with temporary_directory(prefix=prefix) as path:
                yield path
        finally:
            msg = "fixture cleanup failed"
            raise OSError(msg)

    mocker.patch.object(
        tempfile, "TemporaryDirectory", autospec=True, side_effect=temp_root
    )


@pytest.mark.parametrize(
    ("stage_environment", "case"), staging_cases(), indirect=["stage_environment"]
)
def test_stage_output_after_filesystem_faults(
    tmp_path: Path,
    stage_environment: tuple[Path, Path, dict[str, bytes]],
    case: dict[str, object],
    mocker: MockerFixture,
) -> None:
    assert case["schema"] == 1
    assert case["mode"] == "internal-fixture"
    assets, release_json, _ = stage_environment
    output = tmp_path / "dist"
    source = install_staging_copy_faults(output, case, mocker)
    if not case["discard_ok"]:
        install_staging_discard_fault(output, mocker)
    if not case["cleanup_ok"]:
        install_staging_cleanup_fault(mocker)
    expected = object_mapping(case["atomic_expected"])
    expected_output = object_mapping(expected["output"])

    error = {
        "already_exists": (ValueError, "Output already exists"),
        "validation_failed": (subprocess.CalledProcessError, "non-zero"),
        "claim_failed": (PermissionError, "fixture destination denied")
        if case["claim"] == "denied"
        else (FileExistsError, "exists"),
        "copy_failed": (shutil.Error, "fixture file copy")
        if case["draft_verified"]
        else (ValueError, "differs from the verified bundle"),
        "discard_failed": (PermissionError, "fixture output cleanup denied"),
        "cleanup_failed": (OSError, "fixture cleanup failed"),
        "staged": None,
    }[str(expected["result"])]
    with nullcontext() if error is None else pytest.raises(error[0], match=error[1]):
        pypi_provenance.stage("v1.2.3", "a" * 40, assets, release_json, output)

    if expected_output["kind"] == "absent":
        assert not output.exists()
    elif expected_output["kind"] == "foreign":
        sentinel = output / "other-owner"
        assert list(output.iterdir()) == [sentinel]
        assert sentinel.read_bytes() == b"other run"
    else:
        assert expected_output["kind"] == "owned"
        entries = expected_output["entries"]
        assert isinstance(entries, list)
        assert set(entries) <= {"absent", "prefix", "complete"}
        expected_bytes = {
            name: data if entry == "complete" else data[:1]
            for (name, data), entry in zip(source.items(), entries, strict=True)
            if entry != "absent"
        }
        assert {
            entry.name: entry.read_bytes() for entry in output.iterdir()
        } == expected_bytes


@pytest.mark.parametrize("stage_environment", ["valid"], indirect=True)
def test_stage_can_retry_the_same_path_after_interrupted_copy(
    tmp_path: Path,
    stage_environment: tuple[Path, Path, dict[str, bytes]],
    mocker: MockerFixture,
) -> None:
    assets, release_json, _ = stage_environment
    output = tmp_path / "dist"

    def fail_after_first_file(
        src: Path, dst: Path, _approved: dict[str, str], *, receipt: bytes
    ) -> None:
        wheel = next(src.glob("*.whl"))
        pypi_provenance._copy_attested_file(  # noqa: SLF001 -- Copy one complete wheel.
            wheel, dst / wheel.name, receipt=receipt
        )
        msg = "fixture transfer stopped"
        raise OSError(msg)

    fault = mocker.patch.object(
        pypi_provenance,
        "_copy_attested_files",
        autospec=True,
        side_effect=fail_after_first_file,
    )
    with pytest.raises(OSError, match="fixture transfer stopped"):
        pypi_provenance.stage("v1.2.3", "a" * 40, assets, release_json, output)
    assert not output.exists()
    mocker.stop(fault)

    pypi_provenance.stage("v1.2.3", "a" * 40, assets, release_json, output)

    pypi_provenance.check_upload_layout("v1.2.3", output)
    assert {wheel.name: wheel.read_bytes() for wheel in output.glob("*.whl")} == {
        wheel.name: wheel.read_bytes() for wheel in assets.glob("*.whl")
    }


@pytest.mark.parametrize("stage_environment", ["valid"], indirect=True)
def test_stage_rejects_changed_copied_attestation(
    tmp_path: Path,
    stage_environment: tuple[Path, Path, dict[str, bytes]],
    mocker: MockerFixture,
) -> None:
    assets, release_json, _ = stage_environment
    output = tmp_path / "dist"
    copy_files = pypi_provenance._copy_attested_files  # noqa: SLF001 -- Replay before final verification.

    def mutate_after_copy(
        src: Path, dst: Path, approved: dict[str, str], *, receipt: bytes
    ) -> None:
        copy_files(src, dst, approved, receipt=receipt)
        bundle = next(dst.glob("*.attestation"))
        content = bundle.read_bytes()
        bundle.write_bytes(b"(" + content[1:])

    mocker.patch.object(
        pypi_provenance,
        "_copy_attested_files",
        autospec=True,
        side_effect=mutate_after_copy,
    )
    with pytest.raises(ValueError, match="differs from the verified bundle"):
        pypi_provenance.stage("v1.2.3", "a" * 40, assets, release_json, output)

    assert not output.exists()


@pytest.mark.skipif(os.name != "posix", reason="POSIX permits moving an open directory")
@pytest.mark.parametrize("stage_environment", ["valid"], indirect=True)
@pytest.mark.parametrize("case", directory_boundary_cases("copy_receipt"))
def test_attestation_copy_does_not_use_replacement_receipt(
    tmp_path: Path,
    stage_environment: tuple[Path, Path, dict[str, bytes]],
    monkeypatch: pytest.MonkeyPatch,
    case: BoundaryCase,
) -> None:
    assets, release_json, _ = stage_environment
    output = tmp_path / "dist"
    draft = pypi_staging.stage_path(output) / pypi_staging.DRAFT
    original: Path | None = None
    copy = pypi_provenance._copy_attested_file  # noqa: SLF001 -- Move the draft before the real copy.

    def copy_after_replacement(
        source: Path, destination: Path, *, receipt: bytes
    ) -> None:
        nonlocal original
        if original is None:
            original = replace_copy_draft(
                output, replace_stage=case["id"] == "replace_marked_stage"
            )
        copy(source, destination, receipt=receipt)

    monkeypatch.setattr(pypi_provenance, "_copy_attested_file", copy_after_replacement)
    with pytest.raises(ValueError, match="directory changed"):
        pypi_provenance.stage("v1.2.3", "a" * 40, assets, release_json, output)

    assert original is not None
    assert original.is_dir()
    assert not output.exists()
    assert draft.is_dir() is case["expected"]["replacement_retained"]
    assert any(draft.iterdir()) is case["expected"]["replacement_written"]


@pytest.mark.parametrize("stage_environment", ["valid"], indirect=True)
def test_stage_preserves_digest_of_each_verified_wheel(
    tmp_path: Path,
    stage_environment: tuple[Path, Path, dict[str, bytes]],
    mocker: MockerFixture,
) -> None:
    assets, release_json, _ = stage_environment
    output = tmp_path / "dist"
    verify_build = pypi_provenance.verify_build
    verified: list[Path] = []

    def change_previous_wheel(wheel: Path, bundle: Path, commit: str) -> None:
        verify_build(wheel, bundle, commit)
        if not verified:
            verified.append(wheel)
        else:
            with verified[0].open("ab") as changed:
                changed.write(b"new wheel bytes")

    mocker.patch.object(
        pypi_provenance, "verify_build", side_effect=change_previous_wheel
    )
    with pytest.raises(ValueError, match="differs from the verified bundle"):
        pypi_provenance.stage("v1.2.3", "a" * 40, assets, release_json, output)

    assert not output.exists()


@pytest.mark.parametrize(
    "stage_environment", ["valid", "duplicate", "aggregate"], indirect=True
)
def test_stage_preserves_signed_statement_bytes(
    tmp_path: Path, stage_environment: tuple[Path, Path, dict[str, bytes]]
) -> None:
    assets, release_json, source_statements = stage_environment
    output = tmp_path / "dist"

    pypi_provenance.stage("v1.2.3", "a" * 40, assets, release_json, output)

    wheels = list(output.glob("*.whl"))
    statements = {
        wheel.name: Attestation.model_validate_json(
            wheel.with_suffix(".whl.slsa.attestation").read_text(encoding="utf-8")
        ).envelope.statement
        for wheel in wheels
    }

    assert len(list(output.iterdir())) == 6
    assert {wheel.name: wheel.read_bytes() for wheel in wheels} == {
        wheel.name: (assets / wheel.name).read_bytes() for wheel in wheels
    }
    assert statements == {wheel.name: source_statements[wheel.name] for wheel in wheels}


@pytest.mark.parametrize(
    "stage_environment", ["ascending", "descending"], indirect=True
)
def test_stage_chooses_the_least_verified_serialization(
    tmp_path: Path, stage_environment: tuple[Path, Path, dict[str, bytes]]
) -> None:
    assets, release_json, source_statements = stage_environment
    output = tmp_path / "dist"

    pypi_provenance.stage("v1.2.3", "a" * 40, assets, release_json, output)

    selected = {
        wheel.name: Attestation.model_validate_json(
            wheel.with_suffix(".whl.slsa.attestation").read_text(encoding="utf-8")
        ).envelope.signature
        for wheel in output.glob("*.whl")
    }
    assert selected == dict.fromkeys(source_statements, b"A")


def index_data(
    url: str,
    records: list[dict[str, object]],
    template: dict[str, object],
    damage: str,
    *,
    statement_digest: str | None = None,
) -> dict[str, object]:
    if url.endswith("/json"):
        return {"urls": records}
    name = url.split("/")[-2]
    if statement_digest is None:
        statement_digest = hashlib.sha256(b"wheel").hexdigest()
    values: list[dict[str, object]] = []
    for predicate in (
        "https://slsa.dev/provenance/v1",
        "https://docs.pypi.org/attestations/publish/v1",
    ):
        value = copy.deepcopy(template)
        value["envelope"] = attestation(predicate, name, statement_digest)["envelope"]
        values.append(value)
    if damage == "missing":
        values.pop()
    if damage == "duplicate":
        values[1] = values[0]
    return {
        "attestation_bundles": [
            {
                "publisher": {
                    "kind": "GitHub",
                    "repository": "other/repo"
                    if damage == "publisher"
                    else "HayaoSuzuki/hoimin",
                    "workflow": "release.yml",
                    "environment": "pypi"
                    if url.startswith("https://pypi.org/")
                    else "testpypi",
                },
                "attestations": values,
            }
        ]
    }


@pytest.fixture
def verified_index(
    request: pytest.FixtureRequest, mocker: MockerFixture, tmp_path: Path
) -> list[str]:
    original_fetch_json_spec = fetch_json_spec
    original_urlopen_spec = pypi_provenance.urllib.request.urlopen
    original_verify_spec = Attestation.verify
    original_verify_build_spec = pypi_provenance.verify_build
    assert isinstance(request.param, str)
    damage = request.param
    # External index and cryptographic services are controlled at their boundaries;
    # separate recorded-bundle tests exercise real signature/identity rejection.
    template = Attestation.from_bundle(
        Bundle.from_json(json.dumps(recorded_bundle()))
    ).model_dump(mode="json")
    records: list[dict[str, object]] = []
    for platform in PLATFORMS:
        name = f"hoimin-1.2.3-py3-none-{platform}.whl"
        (tmp_path / name).write_bytes(b"wheel")
        records.append(
            {
                "filename": name,
                "digests": {"sha256": hashlib.sha256(b"wheel").hexdigest()},
                "yanked": False,
                "url": (
                    {"host": "http://invalid/"}.get(
                        damage, "https://test-files.pythonhosted.org/packages/"
                    )
                )
                + name,
            }
        )

    def download(_url: str, *, timeout: int) -> io.BytesIO:
        assert timeout > 0
        return io.BytesIO({"bytes": b"modified"}.get(damage, b"wheel"))

    verified: list[str] = []

    def signature(
        self: Attestation, publisher: GitHubPublisher, dist: Distribution
    ) -> tuple[str, None]:
        assert publisher.repository == "HayaoSuzuki/hoimin"
        assert publisher.workflow == "release.yml"
        assert dist.digest == hashlib.sha256(b"wheel").hexdigest()
        verified.append(dist.name)
        return str(
            pypi_provenance.statement_of(self.model_dump(mode="json"))["predicateType"]
        ), None

    def build(_wheel: Path, _bundle: Path, commit: str) -> None:
        assert commit == "a" * 40
        {"source": reject_signature}.get(damage, accept_signature)(["gh"])

    mocker.patch.object(
        pypi_provenance,
        "fetch_json",
        create_autospec(
            original_fetch_json_spec,
            side_effect=lambda url: index_data(url, records, template, damage),
        ),
    )
    mocker.patch.object(
        pypi_provenance.urllib.request,
        "urlopen",
        create_autospec(original_urlopen_spec, side_effect=download),
    )
    mocker.patch.object(
        Attestation,
        "verify",
        create_autospec(original_verify_spec, side_effect=signature),
    )
    mocker.patch.object(
        pypi_provenance,
        "verify_build",
        create_autospec(original_verify_build_spec, side_effect=build),
    )
    return verified


@pytest.mark.parametrize("verified_index", ["valid"], indirect=True)
def test_index_verification_checks_downloads_and_both_signatures(
    tmp_path: Path, verified_index: list[str]
) -> None:
    result = pypi_provenance.verify_index("testpypi", "v1.2.3", "a" * 40, tmp_path)

    assert result
    assert len(verified_index) == 6


@pytest.mark.parametrize(
    "verified_index",
    ["bytes", "publisher", "missing", "duplicate", "source", "host"],
    indirect=True,
)
def test_index_verification_rejects_invalid_publication(
    tmp_path: Path, verified_index: list[str]
) -> None:
    assert verified_index == []

    with pytest.raises(
        (ValueError, subprocess.CalledProcessError),
        match=r"differs|publisher|attestation|non-zero|host",
    ):
        pypi_provenance.verify_index("testpypi", "v1.2.3", "a" * 40, tmp_path)


def test_statement_requires_encoded_text() -> None:
    with pytest.raises(TypeError, match="Invalid encoded"):
        pypi_provenance.statement_of({"envelope": {"statement": 1}})


def test_statement_requires_predicate_type() -> None:
    statement = {"subject": [{"name": "wheel", "digest": {"sha256": "digest"}}]}
    value: dict[str, object] = {
        "envelope": {
            "statement": base64.b64encode(json.dumps(statement).encode()).decode()
        }
    }
    with pytest.raises(TypeError, match="Missing predicate"):
        pypi_provenance.statement_types([value], "wheel", "digest")


def test_inventory_requires_file_list() -> None:
    with pytest.raises(TypeError, match="Missing index file inventory"):
        pypi_provenance.check_inventory({}, {})


def test_stage_refuses_existing_output(tmp_path: Path) -> None:
    output = tmp_path / "dist"
    output.mkdir()
    sentinel = output / "published.whl"
    sentinel.write_bytes(b"published wheel")
    stage = pypi_staging.stage_path(output)
    stage.mkdir()
    (stage / pypi_staging.MARKER).touch()

    with pytest.raises(ValueError, match="Output already exists"):
        pypi_provenance.stage(
            "v1.2.3", "a" * 40, tmp_path, tmp_path / "release", output
        )

    assert not stage.exists()
    assert sentinel.read_bytes() == b"published wheel"


def test_index_requires_stable_tag_and_complete_staging(
    tmp_path: Path, mocker: MockerFixture
) -> None:
    original_fetch_json_spec = fetch_json_spec
    with pytest.raises(ValueError, match="stable release tag"):
        pypi_provenance.verify_index("pypi", "main", "a" * 40, tmp_path)
    fetch = mocker.patch.object(
        pypi_provenance,
        "fetch_json",
        create_autospec(original_fetch_json_spec, side_effect=lambda _: {}),
    )
    with pytest.raises(ValueError, match="staged wheels"):
        pypi_provenance.verify_index("pypi", "v1.2.3", "a" * 40, tmp_path)
    fetch.assert_not_called()


def test_fetch_json_reads_index_response(mocker: MockerFixture) -> None:
    original_urlopen_spec = pypi_provenance.urllib.request.urlopen
    mocker.patch.object(
        pypi_provenance.urllib.request,
        "urlopen",
        create_autospec(
            original_urlopen_spec,
            side_effect=lambda _url, **_kwargs: io.BytesIO(b'{"urls": []}'),
        ),
    )
    assert pypi_provenance.fetch_json("https://pypi.org/example") == {"urls": []}


def test_run_gh_requires_cli_and_passes_working_directory(
    tmp_path: Path, mocker: MockerFixture
) -> None:
    original_which_spec = pypi_provenance.shutil.which
    original_run_spec = pypi_provenance.subprocess.run
    mocker.patch.object(
        pypi_provenance.shutil,
        "which",
        create_autospec(original_which_spec, side_effect=lambda _: None),
    )
    with pytest.raises(FileNotFoundError, match="GitHub CLI"):
        pypi_provenance.run_gh(["attestation"])
    calls = []
    mocker.patch.object(
        pypi_provenance.shutil,
        "which",
        create_autospec(original_which_spec, side_effect=lambda _: "/bin/gh"),
    )
    mocker.patch.object(
        pypi_provenance.subprocess,
        "run",
        create_autospec(
            original_run_spec,
            side_effect=lambda args, **kwargs: calls.append((args, kwargs)),
        ),
    )
    pypi_provenance.run_gh(["attestation"], cwd=tmp_path)
    assert calls[0][0] == ["/bin/gh", "attestation"]
    assert calls[0][1]["cwd"] == tmp_path
    assert calls[0][1]["check"] is True


def provenance_arguments(tmp_path: Path, mode: str) -> list[str]:
    return [
        "provenance",
        mode,
        "--tag",
        "v1.2.3",
        "--commit",
        "a" * 40,
        "--directory",
        str(tmp_path),
    ]


def test_provenance_cli_dispatches_staging(
    tmp_path: Path, mocker: MockerFixture
) -> None:
    stage = mocker.patch.object(pypi_provenance, "stage", autospec=True)
    mocker.patch.object(
        sys,
        "argv",
        [
            *provenance_arguments(tmp_path, "stage"),
            "--output",
            str(tmp_path / "dist"),
            "--release-json",
            str(tmp_path / "release.json"),
        ],
    )

    pypi_provenance.main()

    stage.assert_called_once_with(
        "v1.2.3", "a" * 40, tmp_path, tmp_path / "release.json", tmp_path / "dist"
    )


@pytest.mark.parametrize(
    ("mode", "allow_missing", "expected_output"),
    [("inspect", True, "published=true\n"), ("verify", False, "")],
)
def test_provenance_cli_dispatches_verification(
    tmp_path: Path,
    mocker: MockerFixture,
    mode: str,
    expected_output: str,
    *,
    allow_missing: bool,
) -> None:
    output = tmp_path / "github-output"
    output.touch()
    mocker.patch.dict(os.environ, {"GITHUB_OUTPUT": str(output)})
    verify = mocker.patch.object(
        pypi_provenance, "verify_with_propagation", autospec=True, return_value=True
    )
    mocker.patch.object(
        sys, "argv", [*provenance_arguments(tmp_path, mode), "--index", "testpypi"]
    )

    pypi_provenance.main()

    verify.assert_called_once_with(
        "testpypi", "v1.2.3", "a" * 40, tmp_path, allow_missing=allow_missing
    )
    assert output.read_text() == expected_output


@pytest.mark.parametrize("mode", ["stage", "inspect"])
def test_provenance_cli_requires_mode_specific_arguments(
    tmp_path: Path, mocker: MockerFixture, mode: str
) -> None:

    mocker.patch.object(
        sys,
        "argv",
        [
            "provenance",
            mode,
            "--tag",
            "v1.2.3",
            "--commit",
            "a" * 40,
            "--directory",
            str(tmp_path),
        ],
    )
    with pytest.raises(SystemExit) as error:
        pypi_provenance.main()
    assert error.value.code == 2


@pytest.mark.parametrize("damage", ["bundles", "attestations"])
@pytest.mark.parametrize("verified_index", ["valid"], indirect=True)
def test_index_rejects_malformed_provenance_containers(
    tmp_path: Path,
    mocker: MockerFixture,
    verified_index: list[str],
    damage: str,
) -> None:
    original_fetch_json_spec = fetch_json_spec
    original = pypi_provenance.fetch_json

    def fetch(url: str) -> dict[str, object]:
        value = original(url)
        if not url.endswith("/json"):
            if damage == "bundles":
                value["attestation_bundles"] = []
            else:
                bundles = value["attestation_bundles"]
                assert isinstance(bundles, list)
                container = object_mapping(bundles[0])
                container["attestations"] = None
                value["attestation_bundles"] = [container]
        return value

    mocker.patch.object(
        pypi_provenance,
        "fetch_json",
        create_autospec(original_fetch_json_spec, side_effect=fetch),
    )
    with pytest.raises((TypeError, ValueError), match=r"bundle|Missing attestations"):
        pypi_provenance.verify_index("testpypi", "v1.2.3", "a" * 40, tmp_path)
    assert verified_index == []


@pytest.mark.parametrize("stage_environment", ["valid"], indirect=True)
def test_published_linux_name_survives_download_and_upload_verification(
    tmp_path: Path,
    stage_environment: tuple[Path, Path, dict[str, bytes]],
    mocker: MockerFixture,
) -> None:
    assets, release_json, statements = stage_environment
    original = next(assets.glob("*manylinux*.whl"))
    changed = original.rename(
        original.with_name(
            "hoimin-1.2.3-py3-none-manylinux2014_x86_64.manylinux_2_17_x86_64.whl"
        )
    )
    # The old spelling in SHA256SUMS must not authorize the new name.
    with pytest.raises(ValueError, match="SHA256SUMS wheel entries"):
        pypi_release.prepare_wheels(
            "v1.2.3", release_json, assets, tmp_path / "mismatch"
        )
    write_checksums(assets)
    rows = [
        {
            "name": path.name,
            "state": "uploaded",
            "id": index,
            "digest": f"sha256:{pypi_release.sha256(path)}",
        }
        for index, path in enumerate(sorted(assets.iterdir()), 1)
    ]
    snapshot = {
        "tag_name": "v1.2.3",
        "draft": False,
        "prerelease": False,
        "id": 42,
        "assets": rows,
    }

    def download(_gh: str, _endpoint: str, destination: Path) -> str:
        destination.write_bytes((assets / destination.name).read_bytes())
        return f"sha256:{pypi_release.sha256(destination)}"

    mocker.patch.object(pypi_release_source.shutil, "which", return_value="gh")
    mocker.patch.object(pypi_release_source, "download_asset", side_effect=download)
    mocker.patch.object(pypi_release_source, "check_tag_commit")
    listing = mocker.patch.object(
        pypi_release_source, "read_github_object", return_value=snapshot
    )
    output = tmp_path / "dist"
    pin = pypi_release.sha256(assets / "SHA256SUMS")
    pypi_provenance.stage_release(
        "v1.2.3", "a" * 40, output, expected_manifest_sha256=pin
    )
    pypi_provenance.verify_upload_artifact("v1.2.3", "a" * 40, output)
    assert changed.name in statements
    assert (output / changed.name).read_bytes() == changed.read_bytes()

    # The other spelling is valid in a different release, never mid-download.
    renamed = [
        {**row, "name": original.name} if row["name"] == changed.name else row
        for row in rows
    ]
    listing.side_effect = [snapshot, {**snapshot, "assets": renamed}]
    retry = tmp_path / "retry"
    with pytest.raises(ValueError, match="asset"):
        pypi_provenance.stage_release(
            "v1.2.3", "a" * 40, retry, expected_manifest_sha256=pin
        )
    assert not retry.exists()
