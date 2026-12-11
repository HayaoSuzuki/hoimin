from __future__ import annotations

import hashlib
import io
import json
import os
import subprocess
import sys
import tarfile
import zipfile
from pathlib import Path
from types import SimpleNamespace
from typing import TypedDict

import archive_smoke
import pytest
import wheel_smoke
from test_archive_smoke import ARCHIVE_MEMBERS

ROOT = Path(__file__).resolve().parents[1]
WHEEL_METADATA = (
    "Metadata-Version: 2.4\n"
    "Name: hoimin\n"
    "Version: 1.2.3\n"
    "Requires-Python: >=3.14,<3.16\n"
    "License-Expression: Elastic-2.0\n"
    "Project-URL: Changelog, https://github.com/HayaoSuzuki/hoimin/releases\n"
    "Project-URL: Issues, https://github.com/HayaoSuzuki/hoimin/issues\n"
    "Project-URL: Repository, https://github.com/HayaoSuzuki/hoimin\n"
)


class Fixture(TypedDict):
    schema: int
    mode: str
    kind: str
    receipt: str
    source: str
    edits: dict[str, str | None]
    expected: list[list[str]] | None


def cases() -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/smoke-artifact.jsonl"
    rows = map(json.loads, corpus.read_text(encoding="utf-8").splitlines())
    return [pytest.param(row, id=row["id"]) for row in rows]


def package_bytes(kind: str, executable: bytes) -> bytes:
    output = io.BytesIO()
    if kind == "linux_archive":
        with tarfile.open(fileobj=output, mode="w:gz") as archive:
            for name, original in ARCHIVE_MEMBERS.items():
                data = executable if name == "hoimin" else original
                info = tarfile.TarInfo(name)
                info.size = len(data)
                archive.addfile(info, io.BytesIO(data))
    else:
        with zipfile.ZipFile(output, "w") as archive:
            if kind == "archive":
                for name, original in ARCHIVE_MEMBERS.items():
                    archive.writestr(name, executable if name == "hoimin" else original)
            else:
                archive.writestr("hoimin-1.2.3.dist-info/METADATA", WHEEL_METADATA)
                archive.writestr("hoimin_fixture_executable", executable)
    return output.getvalue()


def sha256(content: bytes) -> str:
    return hashlib.sha256(content).hexdigest()


class SmokeReplay:
    def __init__(self, root: Path, fixture: Fixture) -> None:
        self.root = root
        self.fixture = fixture
        self.binary = {
            "original": b"verified binary",
            "replacement": b"replacement binary",
        }
        self.packages = {
            name: package_bytes(fixture["kind"], data)
            for name, data in self.binary.items()
        }
        self.digests = {sha256(data): name for name, data in self.packages.items()}
        name = {
            "archive": "release.zip",
            "linux_archive": "release.tar.gz",
            "wheel": "hoimin-1.2.3-py3-none-any.whl",
            "abi_wheel": "hoimin-1.2.3-py3-none-manylinux_2_17_x86_64.whl",
        }[fixture["kind"]]
        self.source = root / name
        self.source.write_bytes(self.packages[fixture["source"]])
        self.report = root / "smoke.json"
        self.abi_report = root / "abi.txt"
        self.events: list[list[str]] = []

    def edit_source(self, stage: str) -> None:
        edits = self.fixture["edits"]
        if stage in edits:
            edit = edits[stage]
            if edit is None:
                self.source.unlink()
            else:
                self.source.write_bytes(self.packages[edit])

    def observe_package(self, stage: str, path: Path) -> None:
        self.edit_source(stage)
        assert path.name == self.source.name
        self.events.append([stage, self.digests[sha256(path.read_bytes())]])

    def observe_binary(self, stage: str, path: Path) -> None:
        self.edit_source(stage)
        (label,) = (
            label
            for label, binary in self.binary.items()
            if path.read_bytes() == binary
        )
        self.events.append([stage, label])

    def bind_manifest(self, monkeypatch: pytest.MonkeyPatch) -> None:
        receipt = self.fixture["receipt"]
        monkeypatch.delenv("VALIDATED_MANIFEST_SHA256", raising=False)
        if receipt != "standalone":
            contents = self.packages.get(receipt, self.packages["original"])
            name = "other.zip" if receipt == "missing_asset" else self.source.name
            manifest = f"{sha256(contents)}  {name}\n".encode()
            (self.root / "SHA256SUMS").write_bytes(manifest)
            approved = (
                b"previous manifest" if receipt == "invalid_manifest" else manifest
            )
            monkeypatch.setenv("VALIDATED_MANIFEST_SHA256", sha256(approved))

    def archive_main(self, monkeypatch: pytest.MonkeyPatch) -> int:
        monkeypatch.setenv("ARCHIVE", str(self.source))
        monkeypatch.setenv("VERSION", "1.2.3")
        monkeypatch.setenv("SMOKE_REPORT", str(self.report))
        monkeypatch.setattr(
            archive_smoke, "os", SimpleNamespace(name="posix", environ=os.environ)
        )
        monkeypatch.setattr(
            sys,
            "platform",
            "linux" if self.fixture["kind"] == "linux_archive" else "darwin",
        )
        extract = archive_smoke.extract_binary

        def unpack(path: Path, root: Path, filename: str) -> Path:
            self.observe_package("extract", path)
            return extract(path, root, filename)

        def run(argv: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            assert argv[:2] == ["readelf", "--version-info"]
            self.observe_binary("elf", Path(argv[-1]))
            return subprocess.CompletedProcess(argv, 0, "GLIBC_2.17", "")

        def execute(binary: Path, *_args: object) -> None:
            self.observe_binary("execute", binary)
            self.edit_source("report")

        monkeypatch.setattr(archive_smoke, "extract_binary", unpack)
        monkeypatch.setattr(archive_smoke, "run", run)
        monkeypatch.setattr(archive_smoke, "exercise_cli", execute)
        return archive_smoke.main()

    def wheel_main(self, monkeypatch: pytest.MonkeyPatch) -> int:
        monkeypatch.setenv("HOIMIN_SMOKE_REPORT", str(self.report))
        monkeypatch.delenv("HOIMIN_WHEEL_ABI_REPORT", raising=False)
        if self.fixture["kind"] == "abi_wheel":
            monkeypatch.setenv("HOIMIN_WHEEL_ABI_REPORT", str(self.abi_report))
        monkeypatch.setattr(wheel_smoke, "wheel_path", lambda **_kwargs: self.source)
        monkeypatch.setattr(wheel_smoke.venv.EnvBuilder, "create", lambda *_args: None)
        metadata = wheel_smoke.wheel_metadata

        def read_metadata(path: Path) -> wheel_smoke.WheelMetadata:
            self.observe_package("metadata", path)
            return metadata(path)

        def run(argv: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            if argv[0] == "auditwheel":
                self.observe_package("auditwheel", Path(argv[-1]))
                return subprocess.CompletedProcess(
                    argv, 0, "local ABI observation\n", ""
                )
            if argv[0] == "uvx":
                self.observe_package("uvx", Path(argv[argv.index("--from") + 1]))
            else:
                assert argv[1:4] == ["-m", "pip", "install"]
                self.observe_package("pip", Path(argv[-2]))
            return subprocess.CompletedProcess(argv, 0, "", "")

        def execute(*_args: object) -> None:
            stage, digest = self.events[-1]
            assert stage == "pip"
            self.edit_source("execute")
            self.events.append(["execute", digest])
            self.edit_source("report")

        monkeypatch.setattr(wheel_smoke, "wheel_metadata", read_metadata)
        monkeypatch.setattr(wheel_smoke, "run", run)
        monkeypatch.setattr(wheel_smoke, "exercise_cli", execute)
        return wheel_smoke.main()


@pytest.mark.parametrize("fixture", cases())
def test_smoke_consumes_and_reports_the_same_bytes(
    fixture: Fixture, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    smoke = SmokeReplay(tmp_path, fixture)
    smoke.bind_manifest(monkeypatch)
    archive = "archive" in fixture["kind"]
    run = smoke.archive_main if archive else smoke.wheel_main
    if fixture["expected"] is None:
        with pytest.raises(ValueError, match="manifest"):
            run(monkeypatch)
        assert not smoke.events
        assert not smoke.report.exists()
        assert not smoke.abi_report.exists()
        return

    assert run(monkeypatch) == 0
    evidence = json.loads(smoke.report.read_text())
    smoke.events.append(["report", smoke.digests[evidence["sha256"]]])
    assert smoke.events == fixture["expected"]
    if archive:
        assert evidence["archive"] == smoke.source.name
        (used,) = [name for stage, name in smoke.events if stage == "execute"]
        assert evidence["binary_sha256"] == sha256(smoke.binary[used])
    else:
        assert evidence["wheel"] == smoke.source.name
    if fixture["kind"] == "abi_wheel":
        assert smoke.abi_report.read_text() == "local ABI observation\n"
