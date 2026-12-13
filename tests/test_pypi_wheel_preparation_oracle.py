from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import zipfile
from collections.abc import Generator
from contextlib import ExitStack, contextmanager
from dataclasses import dataclass, field
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from typing import NotRequired, TypedDict
from unittest.mock import patch

import pytest
from test_pypi_release import PLATFORMS, write_checksums, write_wheel
from test_release_wheel_stage_oracle import TransferError, inject_transfer_failures

from tools import pypi_provenance, pypi_release

ROOT = Path(__file__).resolve().parents[1]
VERSION = "1.2.3"
TAG = f"v{VERSION}"
OWNER = b"files from an earlier invocation"
WHEELS = tuple(
    sorted(f"hoimin-{VERSION}-py3-none-{platform}.whl" for platform in PLATFORMS)
)


class Transfer(TypedDict):
    name: str
    count: int


class Retry(TypedDict):
    destination: str
    expected: dict[str, object]


class Fixture(TypedDict):
    schema: int
    mode: str
    id: str
    prior: str
    validation: str
    claim_ok: bool
    missing: str | None
    changed: NotRequired[str]
    transfer: NotRequired[Transfer]
    retry: NotRequired[Retry]
    expected: dict[str, object]
    passes_copy_recheck: bool


class WheelOpenFixture(TypedDict):
    schema: int
    wheel_open: str
    observed: list[dict[str, object]]


class OutputClaimError(OSError):
    """The output directory creation failed before creating the leaf."""


def cases(*, file_access: bool = False) -> list[object]:
    path = ROOT / "formal/HoiminOracle/corpus/pypi-wheel-preparation.jsonl"
    rows = map(json.loads, path.read_text(encoding="utf-8").splitlines())
    return [
        pytest.param(row, id=row["id"])
        for row in rows
        if ("wheel_open" in row) == file_access
    ]


def make_release_inputs(
    root: Path, validation: str, changed: str | None = None
) -> tuple[Path, Path, dict[str, bytes]]:
    assets = root / "assets"
    assets.mkdir()
    for name in WHEELS:
        expression = (
            "MIT"
            if validation == "wheel_failed" and name == WHEELS[-1]
            else "Elastic-2.0"
        )
        write_wheel(assets / name, license_expression=expression)
        if name == changed:
            with zipfile.ZipFile(assets / name, "a") as wheel:
                wheel.comment = b"Local build A"
    write_checksums(assets)
    if validation == "digest_failed":
        sums = assets / "SHA256SUMS"
        lines = sums.read_text(encoding="utf-8").splitlines()
        assert lines[-2].endswith(WHEELS[-1])
        lines[-2] = "0" * 64 + "  " + WHEELS[-1]
        sums.write_text("\n".join(lines) + "\n", encoding="utf-8")
    release_state = root / "release.json"
    release_state.write_text(
        json.dumps({"tagName": TAG, "isDraft": False, "isPrerelease": False}),
        encoding="utf-8",
    )
    return (
        assets,
        release_state,
        {name: (assets / name).read_bytes() for name in WHEELS},
    )


@pytest.mark.parametrize("fixture", cases(file_access=True))
def test_prepare_wheel_file_access_matches_lean(
    tmp_path: Path, fixture: WheelOpenFixture
) -> None:
    assert fixture["schema"] == 1
    event = fixture["wheel_open"]
    if event not in {
        "occupied_draft",
        "extra_draft",
        "linked_readback",
    } and not hasattr(os, "mkfifo"):
        pytest.skip("named pipes require mkfifo")
    assets, release_state, _ = make_release_inputs(tmp_path, "valid")
    checkout = tmp_path / "checkout"
    for name in ("pyproject.toml", *pypi_release.LICENSE_FILES):
        path = checkout / name
        path.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(ROOT / name, path)
    peer = tmp_path / "peer"
    peer.write_bytes(OWNER)
    script = """\
import builtins
import json
import os
import shutil
import sys
from contextlib import contextmanager
from pathlib import Path
from unittest.mock import patch

from tools import pypi_release, pypi_staging
from tools.release_file import NonRegularReleaseFileError

assets, state, checkout, peer = map(Path, sys.argv[1:5])
tag, event = sys.argv[5:]
output = assets.parent / "dist"
stage = pypi_staging.stage_path(output)
wheel = sorted(assets.glob("*.whl"))[0]
foreign = stage / pypi_staging.DRAFT / wheel.name
original_peer = peer.read_bytes()
arguments = tag, state, assets, output
pypi_release.ROOT = checkout
inputs = {
    "release_json": state,
    "manifest": assets / "SHA256SUMS",
    "wheel_digest": wheel,
    "project": checkout / "pyproject.toml",
    "license": checkout / "LICENSE",
}
original = {path: path.read_bytes() for path in inputs.values()}
open_file = builtins.open
sha256 = pypi_release.sha256
claim = pypi_release.new_staging_output
verify = pypi_release._verify_copied_wheels
copying = False
metadata_target = {"wheel_metadata": wheel, "draft_metadata": foreign}.get(event)

def replace_with_fifo(path):
    path.unlink()
    os.mkfifo(path)

def hash_then_replace(path):
    digest = sha256(path)
    if path == metadata_target:
        replace_with_fifo(path)
    return digest

def open_then_replace(file, mode="r", *args, **kwargs):
    if event == "copy_source" and copying and file == wheel and mode == "rb":
        replace_with_fifo(wheel)
    return open_file(file, mode, *args, **kwargs)

@contextmanager
def claim_then_replace(path, **options):
    global copying
    with claim(path, **options) as draft:
        if event == "occupied_draft":
            os.link(peer, foreign)
        copying = True
        try:
            yield draft
        finally:
            copying = False

def verify_then_replace(path, approved, version):
    if event == "draft_digest":
        replace_with_fifo(foreign)
    elif event == "linked_readback":
        foreign.unlink()
        os.link(wheel, foreign)
    elif event == "extra_draft":
        shutil.copyfile(foreign, path / "unapproved.whl")
    verify(path, approved, version)

def observe(result):
    retained = stage.exists()
    if retained:
        identity = (stage / pypi_staging.DRAFT).stat()
        assert (stage / pypi_staging.MARKER).read_bytes() == (
            f"{identity.st_dev}:{identity.st_ino}\\n".encode("ascii")
        )
        if event == "occupied_draft":
            assert foreign.samefile(peer)
        elif event == "linked_readback":
            assert foreign.samefile(wheel)
        else:
            assert foreign.is_fifo()
    if output.exists():
        assert {item.name: item.read_bytes() for item in output.iterdir()} == {
            item.name: item.read_bytes() for item in assets.glob("*.whl")
        }
    print(json.dumps({
        "result": result,
        "published": output.is_dir(),
        "stage_retained": retained,
        "peer_changed": peer.read_bytes() != original_peer,
    }))

if event in inputs:
    replace_with_fifo(inputs[event])
with (
    patch.object(pypi_release, "sha256", hash_then_replace),
    patch.object(builtins, "open", open_then_replace),
    patch.object(pypi_release, "new_staging_output", claim_then_replace),
    patch.object(pypi_release, "_verify_copied_wheels", verify_then_replace),
):
    try:
        pypi_release.prepare_wheels(*arguments)
    except NonRegularReleaseFileError:
        observe("nonregular")
    except ValueError as error:
        if event == "extra_draft":
            assert str(error) == (
                "staged wheel inventory does not match the approved release"
            )
            observe("inventory_mismatch")
        else:
            assert str(error).startswith("unexpected PyPI staging entry"), str(error)
            expected = {
                "occupied_draft": FileExistsError,
                "linked_readback": ValueError,
            }.get(event, NonRegularReleaseFileError)
            assert isinstance(error.__context__, expected), error.__context__
            observe("foreign_stage")
    else:
        observe("prepared")

for path, contents in original.items():
    if path.is_fifo():
        path.unlink()
        path.write_bytes(contents)

if stage.exists():
    try:
        pypi_release.prepare_wheels(*arguments)
    except ValueError as error:
        assert str(error).startswith("unexpected PyPI staging entry"), str(error)
        observe("foreign_stage")
    else:
        raise AssertionError("retry reused an unrecognized draft")
    foreign.unlink()
pypi_release.prepare_wheels(*arguments)
observe("prepared")
"""
    completed = subprocess.run(  # noqa: S603 -- Fixed script and fixture paths.
        [
            sys.executable,
            "-S",
            "-c",
            script,
            str(assets),
            str(release_state),
            str(checkout),
            str(peer),
            TAG,
            event,
        ],
        cwd=ROOT,
        capture_output=True,
        text=True,
        check=False,
        timeout=4,
    )
    assert completed.returncode == 0, completed.stderr
    assert list(map(json.loads, completed.stdout.splitlines())) == fixture["observed"]


def observe_output(
    directory: Path,
    sources: dict[str, bytes],
    prior: str = "absent",
    replacement: tuple[str, bytes] | None = None,
) -> dict[str, object]:
    if not directory.exists():
        return {"kind": "absent"}
    if prior == "file":
        assert directory.read_bytes() == OWNER
        return {"kind": "foreign"}
    if prior == "directory":
        assert {p.name: p.read_bytes() for p in directory.iterdir()} == {
            "owner.txt": OWNER
        }
        return {"kind": "foreign"}

    assert all(path.name in sources for path in directory.iterdir())
    files: dict[str, dict[str, object]] = {}
    for name, original in sources.items():
        path = directory / name
        if not path.exists():
            files[name] = {"kind": "absent"}
        else:
            data = path.read_bytes()
            if replacement == (name, data):
                files[name] = {"kind": "complete_changed"}
                continue
            assert data == original[: len(data)]
            files[name] = (
                {"kind": "complete"}
                if data == original
                else {"kind": "prefix", "count": len(data)}
            )
    return {"kind": "owned", "files": files}


@dataclass
class PreparationReplay:
    assets: Path
    release_state: Path
    source_bytes: dict[str, bytes]
    output: Path
    prior: str = "absent"
    replacement: tuple[str, bytes] | None = None
    claim_attempted: bool = field(default=False, init=False)
    copies: list[str] = field(default_factory=list, init=False)
    validated: list[str] = field(default_factory=list, init=False)

    def instrument(
        self, mocks: ExitStack, *, claim_ok: bool, missing: str | None
    ) -> None:
        require_unused_output = pypi_release._require_unused_output  # noqa: SLF001 -- Replay destination admission.
        validate = pypi_release.validate_wheel
        copyfile = pypi_release.copy_draft_file

        def validate_wheel(wheel: Path, version: str) -> None:
            validate(wheel, version)
            self.validated.append(wheel.name)

        def claim_directory(path: Path, *, parent_fd: int | None = None) -> None:
            assert path == self.output
            self.claim_attempted = True
            assert tuple(self.validated) == WHEELS
            if not claim_ok:
                raise OutputClaimError
            require_unused_output(path, parent_fd=parent_fd)

        def copy_wheel(source: Path, target: Path, *, receipt: bytes) -> None:
            assert self.claim_attempted
            assert source.parent == self.assets
            assert target.name == source.name
            assert not self.output.exists()
            self.copies.append(source.name)
            if source.name == missing:
                source.unlink()
            if self.replacement is not None:
                name, payload = self.replacement
                if source.name == name:
                    source.write_bytes(payload)
            copyfile(source, target, receipt=receipt)

        mocks.enter_context(
            patch.object(
                pypi_release,
                "_require_unused_output",
                autospec=True,
                side_effect=claim_directory,
            )
        )
        mocks.enter_context(
            patch.object(
                pypi_release,
                "validate_wheel",
                autospec=True,
                side_effect=validate_wheel,
            )
        )
        mocks.enter_context(
            patch.object(pypi_release, "copy_draft_file", side_effect=copy_wheel)
        )

    def classify(self, error: OSError | ValueError) -> str:
        if isinstance(error, OutputClaimError):
            return "create_failed"
        if isinstance(error, FileExistsError) and error.filename == str(self.output):
            return "output_exists"
        if isinstance(error, TransferError):
            return f"transfer_failed:{self.copies[-1]}"
        if (
            isinstance(error, FileNotFoundError)
            and self.copies
            and error.filename == str(self.assets / self.copies[-1])
        ):
            return f"source_missing:{self.copies[-1]}"
        if isinstance(error, ValueError):
            outcome = {
                f"checksum mismatch: {WHEELS[-1]}": "digest_failed",
                f"staged wheel checksum mismatch: {WHEELS[-1]}": "copy_digest_failed",
                f"unexpected License-Expression in {WHEELS[-1]}": "wheel_failed",
            }.get(str(error))
            if outcome is not None:
                return outcome
        raise error

    def run(
        self,
        *,
        claim_ok: bool = True,
        missing: str | None = None,
        transfer: Transfer | None = None,
    ) -> dict[str, object]:
        result = "prepared"
        self.claim_attempted = False
        self.copies.clear()
        self.validated.clear()
        with ExitStack() as mocks:
            self.instrument(mocks, claim_ok=claim_ok, missing=missing)
            if transfer is not None:
                inject_transfer_failures(mocks, {transfer["name"]: transfer["count"]})
            try:
                pypi_release.prepare_wheels(
                    TAG, self.release_state, self.assets, self.output
                )
            except (OSError, ValueError) as error:
                result = self.classify(error)
        return {
            "result": result,
            "claim_attempted": self.claim_attempted,
            "copies": self.copies.copy(),
            "output": observe_output(
                self.output, self.source_bytes, self.prior, self.replacement
            ),
        }


@pytest.mark.parametrize("fixture", cases())
def test_prepare_wheel_destination_matches_lean(
    tmp_path: Path, fixture: Fixture
) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    changed = fixture.get("changed")
    assets, release_state, source_bytes = make_release_inputs(
        tmp_path, fixture["validation"], changed
    )
    replacement = None
    if changed is not None:
        original = source_bytes[changed]
        assert original.endswith(b"Local build A")
        replacement = (changed, original[:-1] + b"B")
    output = tmp_path / "staging/nested/dist"
    prior = fixture["prior"]
    if prior == "directory":
        output.mkdir(parents=True)
        (output / "owner.txt").write_bytes(OWNER)
    elif prior == "file":
        output.parent.mkdir(parents=True)
        output.write_bytes(OWNER)
    replay = PreparationReplay(
        assets, release_state, source_bytes, output, prior, replacement
    )
    actual = replay.run(
        claim_ok=fixture["claim_ok"],
        missing=fixture["missing"],
        transfer=fixture.get("transfer"),
    )
    if fixture.get("transfer") is not None:
        assert not output.exists()
    assert actual == fixture["expected"]
    passes_recheck = actual["result"] == "prepared" and all(
        (output / name).read_bytes() == approved
        for name, approved in source_bytes.items()
    )
    assert passes_recheck == fixture["passes_copy_recheck"]
    if "retry" in fixture:
        if fixture["missing"] is not None:
            name = fixture["missing"]
            (assets / name).write_bytes(source_bytes[name])
        retry = fixture["retry"]
        other = (
            tmp_path / "fresh/nested/dist"
            if retry["destination"] == "fresh"
            else output
        )
        retried = PreparationReplay(assets, release_state, source_bytes, other, prior)
        assert retried.run() == retry["expected"]
        if other != output:
            assert (
                observe_output(output, source_bytes, prior, replacement)
                == actual["output"]
            )


def test_copied_metadata_is_checked_on_the_approved_bytes(tmp_path: Path) -> None:
    assets, release_state, source_bytes = make_release_inputs(tmp_path, "wheel_failed")
    source = assets / WHEELS[-1]
    output = tmp_path / "dist"
    validate = pypi_release.validate_wheel

    def validate_during_replacement(wheel: Path, version: str) -> None:
        if wheel != source:
            validate(wheel, version)
            return
        write_wheel(wheel)
        try:
            validate(wheel, version)
        finally:
            wheel.write_bytes(source_bytes[wheel.name])

    with (
        patch.object(
            pypi_release,
            "validate_wheel",
            autospec=True,
            side_effect=validate_during_replacement,
        ),
        pytest.raises(ValueError, match="unexpected License-Expression"),
    ):
        pypi_release.prepare_wheels(TAG, release_state, assets, output)
    assert not output.exists()


def test_failed_private_preparation_is_cleaned_before_attestation_or_public_output(
    tmp_path: Path,
) -> None:
    assets, release_state, _ = make_release_inputs(tmp_path, "valid")
    public = tmp_path / "public"
    private: list[Path] = []

    @contextmanager
    def tracked_temporary_directory(prefix: str) -> Generator[str]:
        with TemporaryDirectory(prefix=prefix, dir=tmp_path) as directory:
            private.append(Path(directory))
            try:
                yield directory
            finally:
                assert not (Path(directory) / "dist").exists()

    def unexpected_attestation(
        _arguments: list[str], *, cwd: Path | None = None
    ) -> None:
        pytest.fail(f"attestation started after private wheel copy failed: {cwd}")

    def unexpected_publish(
        _source: Path, destination: Path, _approved: dict[str, str]
    ) -> None:
        pytest.fail(
            f"publication attempted after private wheel copy failed: {destination}"
        )

    mkdir = Path.mkdir

    def forbid_public_directory(
        path: Path, mode: int = 0o777, *, parents: bool = False, exist_ok: bool = False
    ) -> None:
        assert not path.is_relative_to(public), f"public output attempted: {path}"
        mkdir(path, mode, parents=parents, exist_ok=exist_ok)

    with ExitStack() as mocks:
        mocks.enter_context(
            patch.object(
                pypi_provenance,
                "tempfile",
                new=SimpleNamespace(TemporaryDirectory=tracked_temporary_directory),
            )
        )
        mocks.enter_context(
            patch.object(
                pypi_provenance,
                "run_gh",
                autospec=True,
                side_effect=unexpected_attestation,
            )
        )
        mocks.enter_context(
            patch.object(
                pypi_provenance,
                "_copy_attested_files",
                autospec=True,
                side_effect=unexpected_publish,
            )
        )
        mocks.enter_context(
            patch.object(
                Path, "mkdir", autospec=True, side_effect=forbid_public_directory
            )
        )
        inject_transfer_failures(mocks, {WHEELS[1]: 17})
        with pytest.raises(TransferError):
            pypi_provenance.stage(TAG, "a" * 40, assets, release_state, public)
    assert len(private) == 1
    assert not private[0].exists()
    assert not public.exists()
