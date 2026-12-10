from __future__ import annotations

import json
import shutil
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


class OutputClaimError(OSError):
    """The output directory creation failed before creating the leaf."""


def cases() -> list[object]:
    path = ROOT / "formal/HoiminOracle/corpus/pypi-wheel-preparation.jsonl"
    rows = map(json.loads, path.read_text(encoding="utf-8").splitlines())
    return [pytest.param(row, id=row["id"]) for row in rows]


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
        mkdir = Path.mkdir
        validate = pypi_release.validate_wheel
        copyfile = shutil.copyfile

        def validate_wheel(wheel: Path, version: str) -> None:
            validate(wheel, version)
            self.validated.append(wheel.name)

        def claim_directory(
            path: Path,
            mode: int = 0o777,
            *,
            parents: bool = False,
            exist_ok: bool = False,
        ) -> None:
            if path == self.output and not self.claim_attempted:
                self.claim_attempted = True
                assert tuple(self.validated) == WHEELS
                assert parents
                assert not exist_ok
                if not claim_ok:
                    raise OutputClaimError
            mkdir(path, mode, parents=parents, exist_ok=exist_ok)

        def copy_wheel(source: Path, target: Path) -> Path:
            assert self.claim_attempted
            assert source.parent == self.assets
            assert target == self.output / source.name
            self.copies.append(source.name)
            if source.name == missing:
                source.unlink()
            if self.replacement is not None:
                name, payload = self.replacement
                if source.name == name:
                    source.write_bytes(payload)
            return copyfile(source, target)

        mocks.enter_context(
            patch.object(Path, "mkdir", autospec=True, side_effect=claim_directory)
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
            patch.object(shutil, "copyfile", autospec=True, side_effect=copy_wheel)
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
        assert (
            observe_output(output, source_bytes, prior, replacement) == actual["output"]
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
    assets, release_state, source_bytes = make_release_inputs(tmp_path, "valid")
    public = tmp_path / "public"
    private: list[Path] = []

    @contextmanager
    def tracked_temporary_directory(prefix: str) -> Generator[str]:
        with TemporaryDirectory(prefix=prefix, dir=tmp_path) as directory:
            private.append(Path(directory))
            try:
                yield directory
            finally:
                staged = Path(directory) / "dist"
                assert {path.name: path.read_bytes() for path in staged.iterdir()} == {
                    WHEELS[0]: source_bytes[WHEELS[0]],
                    WHEELS[1]: source_bytes[WHEELS[1]][:17],
                }

    def unexpected_attestation(
        _arguments: list[str], *, cwd: Path | None = None
    ) -> None:
        pytest.fail(f"attestation started after private wheel copy failed: {cwd}")

    def unexpected_publish(_source: Path, destination: Path) -> None:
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
                shutil, "copytree", autospec=True, side_effect=unexpected_publish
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
