from __future__ import annotations

import hashlib
import io
import json
import os
import subprocess
import sys
import tarfile
import venv
import zipfile
from collections.abc import Callable
from compression import zstd
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import create_autospec

import archive_smoke
import pytest
from archive_smoke import extract_binary
from pytest_mock import MockerFixture
from wheel_smoke import exercise_cli

ARCHIVE_MEMBERS = {
    "hoimin": b"artifact binary",
    "README.md": b"notice",
    "LICENSE": b"notice",
    "vendor/ruff_python_parser/LICENSE": b"notice",
    "licenses/zstandard.txt": b"notice",
}


def run_smoke_commands(
    version: str,
) -> Callable[
    ..., subprocess.CompletedProcess[str] | subprocess.CompletedProcess[bytes]
]:
    def run(
        argv: list[str], **kwargs: object
    ) -> subprocess.CompletedProcess[str] | subprocess.CompletedProcess[bytes]:
        if argv[1] == "--version":
            return subprocess.CompletedProcess(argv, 0, f"hoimin {version}\n", "")
        if argv[1] == "--help":
            return subprocess.CompletedProcess(argv, 0, "Usage: hoimin", "")
        assert kwargs["text"] is False
        if argv[1] == "progress":
            receipt = json.dumps(
                {
                    "inputs": [
                        {"source": path, "usable": True, "reason": None}
                        for path in argv[2:]
                    ]
                }
            ).encode()
            return subprocess.CompletedProcess(argv, 0, receipt, b"")
        output = (
            b'{"kind":"run_started","run_id":"fixture","schema_version":10,"sequence":1,'
            b'"resource_control":{"mode":"best_effort","mechanism":"fixture"}}\n'
            b'{"kind":"baseline_finished","run_id":"fixture","schema_version":10,"sequence":2,'
            b'"termination":{"Exit":0},"elapsed_ms":1,"resource_mode":"best_effort",'
            b'"output":{"token":"spool","retained":0,"observed":0}}\n'
            b'{"kind":"mutant_started","run_id":"fixture","schema_version":10,"sequence":3,'
            b'"mutant_id":"fixture-mutant","mutant_sequence":1}\n'
            b'{"kind":"mutant_finished","run_id":"fixture","schema_version":10,"sequence":4,'
            b'"candidate":{"id":"fixture-mutant","sequence":1},"resource_mode":"best_effort",'
            b'"outcome":{"executed":{"termination":{"Exit":1},'
            b'"output_state":"complete","output":{"token":"spool","retained":0,"observed":0},'
            b'"elapsed":{"secs":0,"nanos":1}}},"status":"killed"}\n'
            b'{"kind":"run_finished","run_id":"fixture","schema_version":10,"sequence":5,'
            b'"complete":true,"exit_code":0,'
            b'"counts":{"killed":1,"survived":0,"timeout":0,"out_of_memory":0,'
            b'"process_limit":0,"error":0,"not_run":0,"inconclusive":0,"score":1.0}}\n'
        )
        report = Path(argv[argv.index("--report-out") + 1])
        report.write_bytes(zstd.compress(output))
        return subprocess.CompletedProcess(argv, 0, output, b"")

    return run


def write_zip(archive: Path) -> None:
    with zipfile.ZipFile(archive, "w") as stream:
        for name, data in ARCHIVE_MEMBERS.items():
            stream.writestr(name, data)


def write_tar(archive: Path) -> None:
    with tarfile.open(archive, "w:gz") as stream:
        for name, data in ARCHIVE_MEMBERS.items():
            info = tarfile.TarInfo(name)
            info.size = len(data)
            stream.addfile(info, io.BytesIO(data))


@pytest.mark.parametrize(
    ("kind", "write_archive"), [("zip", write_zip), ("tar.gz", write_tar)]
)
def test_extracts_exact_binary_without_using_archive_paths(
    tmp_path: Path, kind: str, write_archive: Callable[[Path], None]
) -> None:
    archive = tmp_path / f"release.{kind}"
    write_archive(archive)

    result = extract_binary(archive, tmp_path / "unpacked", "hoimin")

    assert result.read_bytes() == b"artifact binary"
    assert list(result.parent.iterdir()) == [result]


def test_corrupt_zip_member_never_leaves_an_executable(tmp_path: Path) -> None:
    archive = tmp_path / "release.zip"
    payload = b"a" * (128 * 1024) + b"checked when reaching the end"
    with zipfile.ZipFile(archive, "w") as stream:
        for name, data in {**ARCHIVE_MEMBERS, "hoimin": payload}.items():
            stream.writestr(name, data)
    wire = archive.read_bytes()
    offset = wire.index(payload) + len(payload) - 1
    archive.write_bytes(wire[:offset] + b"!" + wire[offset + 1 :])

    with pytest.raises(zipfile.BadZipFile, match="Bad CRC"):
        extract_binary(archive, tmp_path / "unpacked", "hoimin")

    assert set(tmp_path.iterdir()) == {archive}


@pytest.mark.parametrize(
    ("binary_names", "binary_type", "linkname"),
    [
        pytest.param(["../hoimin"], tarfile.REGTYPE, "", id="traversal"),
        pytest.param(["hoimin", "hoimin"], tarfile.REGTYPE, "", id="duplicate"),
        pytest.param(["hoimin"], tarfile.SYMTYPE, "elsewhere", id="link"),
    ],
)
def test_rejects_unexpected_duplicate_and_link_members(
    tmp_path: Path, binary_names: list[str], binary_type: bytes, linkname: str
) -> None:
    archive = tmp_path / "release.tar.gz"
    with tarfile.open(archive, "w:gz") as stream:
        for name in binary_names:
            info = tarfile.TarInfo(name)
            info.type = binary_type
            info.linkname = linkname
            stream.addfile(info, io.BytesIO(b""))
        for name in list(ARCHIVE_MEMBERS)[1:]:
            stream.addfile(tarfile.TarInfo(name), io.BytesIO(b""))

    with pytest.raises(AssertionError):
        extract_binary(archive, tmp_path / "unpacked", "hoimin")

    assert not (tmp_path / "unpacked").exists()


def test_missing_executable_cannot_fall_back_to_path(tmp_path: Path) -> None:
    with pytest.raises(FileNotFoundError):
        exercise_cli(
            tmp_path / "missing-hoimin",
            Path(sys.executable),
            tmp_path / "fixture",
            "0.3.0",
        )


def test_version_mismatch_stops_before_mutation(
    tmp_path: Path, mocker: MockerFixture
) -> None:
    command = mocker.patch(
        "wheel_smoke.run",
        return_value=subprocess.CompletedProcess([], 0, "hoimin 99.0.0", ""),
    )

    with pytest.raises(AssertionError):
        exercise_cli(
            Path(sys.executable), Path(sys.executable), tmp_path / "fixture", "0.3.0"
        )

    assert command.call_count == 1


def test_preview_version_matches_python_metadata_spelling(
    tmp_path: Path, mocker: MockerFixture
) -> None:
    mocker.patch(
        "wheel_smoke.run",
        side_effect=run_smoke_commands("0.3.0-dev.123"),
    )

    exercise_cli(
        Path(sys.executable), Path(sys.executable), tmp_path / "fixture", "0.3.0.dev123"
    )


def test_zip_symlink_is_not_executed(tmp_path: Path) -> None:
    archive = tmp_path / "release.zip"
    with zipfile.ZipFile(archive, "w") as stream:
        for name, mode in [
            ("hoimin", 0o120777),
            ("README.md", 0o100644),
            ("LICENSE", 0o100644),
            ("vendor/ruff_python_parser/LICENSE", 0o100644),
            ("licenses/zstandard.txt", 0o100644),
        ]:
            info = zipfile.ZipInfo(name)
            info.create_system = 3
            info.external_attr = mode << 16
            stream.writestr(info, b"not an executable")

    with pytest.raises(AssertionError):
        extract_binary(archive, tmp_path / "unpacked", "hoimin")

    assert not (tmp_path / "unpacked").exists()


@pytest.mark.skipif(os.name == "nt", reason="Unix venv interpreter symlink contract")
def test_venv_interpreter_symlink_keeps_its_environment(
    tmp_path: Path, mocker: MockerFixture
) -> None:
    environment = tmp_path / "venv"
    venv.EnvBuilder(symlinks=True).create(environment)
    python = environment / "bin/python"

    command = mocker.patch(
        "wheel_smoke.run",
        side_effect=run_smoke_commands("0.3.0"),
    )

    exercise_cli(Path(sys.executable), python, tmp_path / "fixture", "0.3.0")

    assert python.is_symlink()
    assert command.call_args_list[-2].args[0][-4] == str(python.absolute())


@pytest.mark.parametrize(
    ("system", "glibc_symbols"),
    [("darwin", None), ("linux", [[2, 17], [2, 35]])],
)
def test_archive_smoke_report_binds_archive_and_extracted_binary(
    tmp_path: Path,
    mocker: MockerFixture,
    system: str,
    glibc_symbols: list[list[int]] | None,
) -> None:
    original_exercise_cli_spec = archive_smoke.exercise_cli
    original_run_spec = archive_smoke.run
    archive = tmp_path / "release.zip"
    write_zip(archive)
    archive_digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    report = tmp_path / "report.json"
    mocker.patch.dict(os.environ, {"ARCHIVE": str(archive)})
    mocker.patch.dict(os.environ, {"VERSION": "1.2.3"})
    mocker.patch.dict(os.environ, {"SMOKE_REPORT": str(report)})
    mocker.patch.object(sys, "platform", system)
    mocker.patch.object(
        archive_smoke, "os", SimpleNamespace(name="posix", environ=os.environ)
    )
    mocker.patch.object(archive_smoke.platform, "platform", return_value="test-system")
    mocker.patch.object(archive_smoke.platform, "machine", return_value="test-machine")
    mocker.patch.object(archive_smoke.platform, "python_version", return_value="3.14.9")
    mocker.patch.object(
        archive_smoke.platform, "libc_ver", return_value=("glibc", "2.35")
    )
    extracted: list[tuple[Path, bytes, Path, Path, str]] = []
    read_bytes = Path.read_bytes

    def keep_binary_out_of_memory(path: Path) -> bytes:
        assert path.parent.name != "unpacked"
        return read_bytes(path)

    mocker.patch.object(
        Path, "read_bytes", autospec=True, side_effect=keep_binary_out_of_memory
    )

    def exercise(binary: Path, python: Path, project: Path, version: str) -> None:
        extracted.append((binary, read_bytes(binary), python, project, version))
        archive.write_bytes(b"replacement after extracting the original")

    mocker.patch.object(
        archive_smoke,
        "exercise_cli",
        create_autospec(original_exercise_cli_spec, side_effect=exercise),
    )
    mocker.patch.object(
        archive_smoke,
        "run",
        create_autospec(
            original_run_spec,
            side_effect=lambda *_args, **_kwargs: subprocess.CompletedProcess(
                [], 0, "GLIBC_2.17 GLIBC_2.35", ""
            ),
        ),
    )

    result = archive_smoke.main()
    evidence = json.loads(report.read_text(encoding="utf-8"))

    assert result == 0
    assert evidence["archive"] == archive.name
    assert evidence["version"] == "1.2.3"
    assert evidence["system"] == "test-system"
    assert evidence["machine"] == "test-machine"
    assert evidence["python"] == "3.14.9"
    assert evidence["libc"] == ["glibc", "2.35"]
    assert "" not in evidence
    assert evidence["sha256"] == archive_digest
    assert (
        evidence["binary_sha256"]
        == hashlib.sha256(ARCHIVE_MEMBERS["hoimin"]).hexdigest()
    )
    assert evidence.get("glibc_symbols") == glibc_symbols
    assert len(extracted) == 1
    binary, contents, python, project, version = extracted[0]
    assert contents == ARCHIVE_MEMBERS["hoimin"]
    assert python == Path(sys.executable)
    assert version == "1.2.3"
    assert project.parent == binary.parent.parent
    assert not binary.exists()


def test_linux_archive_smoke_inspects_extracted_binary_version_information(
    tmp_path: Path, mocker: MockerFixture
) -> None:
    archive = tmp_path / "release.zip"
    write_zip(archive)
    report = tmp_path / "report.json"
    mocker.patch.dict(
        os.environ,
        {"ARCHIVE": str(archive), "VERSION": "1.2.3", "SMOKE_REPORT": str(report)},
    )
    mocker.patch.object(sys, "platform", "linux")
    mocker.patch.object(
        archive_smoke, "os", SimpleNamespace(name="posix", environ=os.environ)
    )
    expected_environment = dict(os.environ)
    expected_environment.pop("PYTHONPATH", None)
    expected_environment.pop("PYTHONHOME", None)
    expected_environment.pop("VIRTUAL_ENV", None)
    expected_environment["PYTHONNOUSERSITE"] = "1"
    exercise = create_autospec(archive_smoke.exercise_cli)
    mocker.patch.object(archive_smoke, "exercise_cli", exercise)
    runner = create_autospec(
        archive_smoke.run,
        return_value=subprocess.CompletedProcess([], 0, "GLIBC_2.17", ""),
    )
    mocker.patch.object(archive_smoke, "run", runner)

    result = archive_smoke.main()

    assert result == 0
    exercise.assert_called_once()
    binary = exercise.call_args.args[0]
    runner.assert_called_once_with(
        ["readelf", "--version-info", str(binary)],
        cwd=binary.parent.parent,
        env=expected_environment,
    )
    assert json.loads(report.read_text(encoding="utf-8"))["glibc_symbols"] == [[2, 17]]
