from __future__ import annotations

import builtins
import hashlib
import io
import json
import os
import stat
import subprocess
import sys
import tarfile
import zipfile
from collections.abc import Callable
from pathlib import Path
from types import SimpleNamespace
from typing import BinaryIO, NotRequired, TypedDict, cast, override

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


class FilePlan(TypedDict):
    opened: str
    replacement: NotRequired[str]


class InputFiles(TypedDict):
    artifact: FilePlan
    manifest: FilePlan


class Fixture(TypedDict):
    schema: int
    mode: str
    kind: str
    receipt: str
    source: str
    edits: dict[str, str | None]
    expected: list[list[str]] | None
    files: NotRequired[InputFiles]


class Startup(TypedDict):
    entry: str
    optimization: int
    transport: str


class StartupFixture(TypedDict):
    startup: Startup
    admitted: bool


class ArchiveCopyPlan(TypedDict):
    kind: str
    source: list[int]
    failure: str
    after_chunks: int


class ArchiveCopyFixture(TypedDict):
    archive_copy: ArchiveCopyPlan
    read_sizes: list[int]
    published: list[int] | None


class ManifestScan(TypedDict):
    wire: list[int]
    row: list[int]
    chunk_bytes: int


class ManifestScanFixture(TypedDict):
    manifest_scan: ManifestScan
    listed: bool


def cases(section: str = "pipeline") -> list[object]:
    corpus = ROOT / "formal/HoiminOracle/corpus/smoke-artifact.jsonl"
    rows = map(json.loads, corpus.read_text(encoding="utf-8").splitlines())
    return [
        pytest.param(row, id=row["id"])
        for row in rows
        if next(
            (
                key
                for key in ("files", "startup", "archive_copy", "manifest_scan")
                if key in row
            ),
            "pipeline",
        )
        == section
    ]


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
        compression = zipfile.ZIP_DEFLATED if kind == "archive" else zipfile.ZIP_STORED
        with zipfile.ZipFile(output, "w", compression=compression) as archive:
            if kind == "archive":
                for name, original in ARCHIVE_MEMBERS.items():
                    archive.writestr(name, executable if name == "hoimin" else original)
            else:
                archive.writestr("hoimin-1.2.3.dist-info/METADATA", WHEEL_METADATA)
                archive.writestr("hoimin_fixture_executable", executable)
    return output.getvalue()


def sha256(content: bytes) -> str:
    return hashlib.sha256(content).hexdigest()


@pytest.mark.parametrize("tail_changed", [False, True])
def test_snapshot_hashes_all_manifest_chunks_after_a_matching_row(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, *, tail_changed: bool
) -> None:
    source = tmp_path / "release.zip"
    source.write_bytes(b"verified artifact")
    digest = sha256(source.read_bytes())
    expected_row = f"{digest}  {source.name}".encode()
    limit = 64 * 1024
    manifest = b"x" * (limit - 7) + b"\r" + expected_row + b"\r\n" + b"y" * limit
    delivered = manifest[:-1] + b"z" if tail_changed else manifest
    sizes: list[int] = []

    class BoundedManifest(io.BytesIO):
        @override
        def read(self, size: int | None = -1, /) -> bytes:
            assert size is not None
            assert 0 < size <= limit
            data = super().read(size)
            sizes.append(len(data))
            return data

    open_file = cast("Callable[..., BinaryIO]", builtins.open)

    def open_input(path: Path, *args: object, **kwargs: object) -> BinaryIO:
        if path == tmp_path / "SHA256SUMS":
            return cast("BinaryIO", BoundedManifest(delivered))
        return open_file(path, *args, **kwargs)

    monkeypatch.setattr(wheel_smoke, "open", open_input, raising=False)
    snapshot = tmp_path / "snapshot"
    snapshot.mkdir()
    if tail_changed:
        with pytest.raises(ValueError, match="differs from the validation job"):
            wheel_smoke.snapshot_artifact(
                source, snapshot, manifest_sha256=sha256(manifest)
            )
    else:
        captured, observed = wheel_smoke.snapshot_artifact(
            source, snapshot, manifest_sha256=sha256(manifest)
        )
        assert captured.read_bytes() == source.read_bytes()
        assert observed == digest
    assert sum(sizes) == len(delivered)
    assert sizes[-1] == 0


@pytest.mark.parametrize("fixture", cases("manifest_scan"))
def test_manifest_scanner_matches_the_modeled_row_and_hashes_the_full_input(
    fixture: ManifestScanFixture, monkeypatch: pytest.MonkeyPatch
) -> None:
    scan = fixture["manifest_scan"]
    wire = bytes(scan["wire"])
    row = bytes(scan["row"])
    monkeypatch.setattr(wheel_smoke, "_SMOKE_MANIFEST_CHUNK_BYTES", scan["chunk_bytes"])
    with io.BytesIO(wire) as stream:
        digest, listed = wheel_smoke.read_smoke_manifest(stream, row)

    assert digest == sha256(wire)
    assert listed == fixture["listed"]
    assert listed == (row in wire.splitlines())


@pytest.mark.parametrize("fixture", cases("archive_copy"))
def test_archive_extraction_reads_and_publishes_the_modeled_bytes(
    fixture: ArchiveCopyFixture, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    plan = fixture["archive_copy"]
    unit = 32 * 1024  # Lean's two-unit read bound represents the 64 KiB Python read.
    is_zip = plan["kind"] == "archive"
    archive = tmp_path / ("release.zip" if is_zip else "release.tar.gz")
    archive.write_bytes(
        package_bytes(
            plan["kind"], b"".join(bytes([byte]) * unit for byte in plan["source"])
        )
    )
    root = tmp_path / "unpacked"
    binary = root / "hoimin"
    failure = plan["failure"]
    injected_error = f"injected archive {failure} failure"
    occupied = failure == "occupied"
    if occupied:
        root.mkdir()
        binary.write_bytes(b"previous file")
    reader = zipfile.ZipExtFile if is_zip else tarfile.ExFileObject
    read = cast("Callable[[BinaryIO, int], bytes]", reader.read)
    reads: list[int] = []

    def read_chunk(stream: BinaryIO, size: int = -1) -> bytes:
        assert 0 < size <= 2 * unit
        assert binary.exists() == occupied
        if failure == "read" and len(reads) == plan["after_chunks"]:
            raise OSError(injected_error)
        data = read(stream, size)
        reads.append(len(data))
        return data

    def fail_rename(_staged: Path, target: Path) -> Path:
        assert target == binary
        assert not binary.exists()
        raise OSError(injected_error)

    monkeypatch.setattr(reader, "read", read_chunk)
    if failure == "rename":
        monkeypatch.setattr(Path, "replace", fail_rename)

    published = fixture["published"]
    if published is not None:
        assert archive_smoke.extract_binary(archive, root, binary.name) == binary
        assert binary.read_bytes() == b"".join(
            bytes([byte]) * unit for byte in published
        )
        if os.name != "nt":
            assert stat.S_IMODE(binary.stat().st_mode) == 0o755
    elif occupied:
        with pytest.raises(FileExistsError):
            archive_smoke.extract_binary(archive, root, binary.name)
        assert binary.read_bytes() == b"previous file"
    else:
        error, message = (
            (AssertionError, "empty packaged executable")
            if failure == "none"
            else (OSError, injected_error)
        )
        with pytest.raises(error, match=message):
            archive_smoke.extract_binary(archive, root, binary.name)
        assert not root.exists()
    assert reads == [size * unit for size in fixture["read_sizes"]]
    assert set(tmp_path.iterdir()) == (
        {archive, root} if binary.exists() else {archive}
    )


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


def install_input(path: Path, entry: str, contents: bytes, other: bytes) -> None:
    if entry == "regular":
        path.write_bytes(contents)
        return
    path.unlink(missing_ok=True)
    if entry.startswith("symlink_to_"):
        target = path.with_name(f"{path.name}-target")
        install_input(target, entry.removeprefix("symlink_to_"), contents, other)
        path.symlink_to(target)
    elif entry == "fifo":
        assert hasattr(os, "mkfifo")
        os.mkfifo(path)
    elif entry == "directory":
        path.mkdir()
    elif entry == "different_bytes":
        path.write_bytes(other)
    else:
        assert entry == "missing"


def exercise_artifact_file_admission(directory: Path) -> None:
    fixture = cast("Fixture", json.loads((directory / "case.json").read_bytes()))
    source = directory / "release.zip"
    manifest = directory / "SHA256SUMS"
    snapshot = directory / "snapshot"
    snapshot.mkdir()
    original = b"original artifact"
    other = b"replacement artifact"
    approved = f"{sha256(original)}  {source.name}\n".encode()
    different = f"{sha256(other)}  {source.name}\n".encode()
    source.write_bytes(original)
    manifest.write_bytes(approved)
    standalone = fixture["receipt"] == "standalone"
    if standalone:
        install_input(
            manifest, fixture["files"]["manifest"]["opened"], approved, different
        )
    planned = {
        source: (fixture["files"]["artifact"], original, other),
        manifest: (fixture["files"]["manifest"], approved, different),
    }
    open_file = cast("Callable[..., BinaryIO]", builtins.open)

    def open_input(
        path: str | bytes | os.PathLike[str] | int, *args: object, **kwargs: object
    ) -> BinaryIO:
        key = Path(os.fsdecode(path)) if not isinstance(path, int) else None
        if key is None or key not in planned:
            return open_file(path, *args, **kwargs)
        assert not (standalone and key == manifest), (
            "standalone smoke opened the manifest"
        )
        plan, contents, alternate = planned.pop(key)
        install_input(key, plan["opened"], contents, alternate)
        stream = open_file(path, *args, **kwargs)
        if "replacement" in plan:
            try:
                # The stream is already open when the path changes.
                incoming = key.with_name(f"{key.name}-replacement")
                install_input(incoming, plan["replacement"], contents, alternate)
                incoming.replace(key)
            except BaseException:
                stream.close()
                raise
        return stream

    with pytest.MonkeyPatch.context() as monkeypatch:
        monkeypatch.setattr(builtins, "open", open_input)
        monkeypatch.setattr(io, "open", open_input)
        artifact, digest = wheel_smoke.snapshot_artifact(
            source, snapshot, manifest_sha256=None if standalone else sha256(approved)
        )
    assert source not in planned
    assert standalone == (manifest in planned)
    assert artifact.read_bytes() == original
    assert digest == sha256(original)


@pytest.mark.parametrize("fixture", cases("files"))
def test_smoke_admits_opened_artifact_and_manifest(
    fixture: Fixture, tmp_path: Path
) -> None:
    plans = (fixture["files"]["artifact"], fixture["files"]["manifest"])
    entries = [
        entry
        for plan in plans
        for entry in (plan["opened"], plan.get("replacement", ""))
    ]
    if any("fifo" in entry for entry in entries) and not hasattr(os, "mkfifo"):
        pytest.skip("FIFO fixtures require mkfifo")
    if os.name == "nt" and (
        any("replacement" in plan for plan in plans)
        or any(entry.startswith("symlink_to_") for entry in entries)
    ):
        pytest.skip("this fixture uses POSIX link or rename behavior")
    (tmp_path / "case.json").write_text(json.dumps(fixture), encoding="utf-8")
    program = (
        "import sys; from pathlib import Path; sys.path.insert(0, sys.argv[1]); "
        "from test_smoke_artifact_oracle import exercise_artifact_file_admission; "
        "exercise_artifact_file_admission(Path(sys.argv[2]))"
    )
    # Bound the test process even if it waits at the OS open.
    observed = subprocess.run(  # noqa: S603
        [sys.executable, "-c", program, str(ROOT / "tests"), str(tmp_path)],
        capture_output=True,
        text=True,
        check=False,
        timeout=8,
    )
    if fixture["expected"] is not None:
        assert observed.returncode == 0, observed.stderr
        return
    assert observed.returncode == 1, observed.stderr
    if any("fifo" in entry for entry in entries) or "directory" in entries:
        expected = "smoke input must be a regular file"
        if os.name != "nt" or "directory" not in entries:
            assert expected in observed.stderr
        else:
            assert expected in observed.stderr or "PermissionError" in observed.stderr
    elif "missing" in entries:
        assert "FileNotFoundError" in observed.stderr
    else:
        assert "differs from the" in observed.stderr


@pytest.mark.parametrize("fixture", cases("startup"))
def test_smoke_requires_active_assertions(
    fixture: StartupFixture, tmp_path: Path
) -> None:
    startup = fixture["startup"]
    entry = startup["entry"]
    optimize = startup["optimization"]
    missing = str(tmp_path / "missing-input")
    environment = dict(
        os.environ, ARCHIVE=missing, HOIMIN_WHEEL=missing, VERSION="1.2.3"
    )
    environment.pop("PYTHONOPTIMIZE", None)
    command = [sys.executable]
    if startup["transport"] == "environment":
        environment["PYTHONOPTIMIZE"] = str(optimize)
    elif optimize:
        command.append("-" + ("O" * optimize))

    if entry == "exercise_cli":
        program = (
            "import sys; from pathlib import Path; sys.path.insert(0, sys.argv[1]); "
            "from wheel_smoke import exercise_cli; "
            "exercise_cli(Path(sys.argv[2]), Path(sys.executable), "
            "Path(sys.argv[2]), '1.2.3')"
        )
        command.extend(["-c", program, str(ROOT / "tests"), missing])
    else:
        command.append(str(ROOT / "tests" / f"{entry}_smoke.py"))

    # The command uses the test interpreter and local release smoke entry points.
    observed = subprocess.run(  # noqa: S603
        command, env=environment, capture_output=True, text=True, check=False, timeout=8
    )
    assert observed.returncode == 1, observed.stderr
    if fixture["admitted"]:
        expected = (
            "HOIMIN_WHEEL does not exist" if entry == "wheel" else "FileNotFoundError"
        )
    else:
        expected = "artifact smoke requires Python assertions"
    assert expected in observed.stderr
