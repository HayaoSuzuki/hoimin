"""Run a verified release archive outside the checkout; private CI helper."""

from __future__ import annotations

import hashlib
import json
import os
import platform
import re
import shutil
import stat
import sys
import tarfile
import tempfile
import zipfile
from contextlib import ExitStack
from pathlib import Path

from wheel_smoke import (
    exercise_cli,
    isolated_environment,
    require_smoke_assertions,
    run,
    snapshot_artifact,
)

ARCHIVE_COPY_CHUNK_BYTES = 64 * 1024


def extract_binary(archive: Path, root: Path, binary_name: str) -> Path:
    expected = {
        binary_name,
        "README.md",
        "LICENSE",
        "vendor/ruff_python_parser/LICENSE",
        "licenses/zstandard.txt",
    }
    binary = root / binary_name
    with tempfile.TemporaryDirectory(prefix="unpack-", dir=root.parent) as staging:
        staged = Path(staging) / binary_name
        with ExitStack() as stack:
            if archive.suffix == ".zip":
                zipped = stack.enter_context(zipfile.ZipFile(archive))
                members = zipped.infolist()
                assert len(members) == len(expected)
                assert {m.filename for m in members} == expected
                assert all(
                    stat.S_IFMT(m.external_attr >> 16) in {0, stat.S_IFREG}
                    for m in members
                )
                stream = stack.enter_context(zipped.open(binary_name))
            else:
                tarred = stack.enter_context(tarfile.open(archive, "r:gz"))
                entries = tarred.getmembers()
                assert len(entries) == len(expected)
                assert {m.name for m in entries} == expected
                assert all(m.isfile() for m in entries)
                member = tarred.extractfile(binary_name)
                assert member is not None
                stream = stack.enter_context(member)
            # Copy only the selected regular member to a fixed local name.
            with staged.open("xb") as destination:
                shutil.copyfileobj(stream, destination, length=ARCHIVE_COPY_CHUNK_BYTES)
                assert destination.tell() > 0, "empty packaged executable"

        staged.chmod(0o755)
        root.mkdir()
        try:
            staged.replace(binary)
        except OSError:
            root.rmdir()
            raise
    return binary


def main() -> int:
    require_smoke_assertions()
    source = Path(os.environ["ARCHIVE"]).resolve(strict=True)
    version = os.environ["VERSION"]
    with tempfile.TemporaryDirectory(prefix="hoimin-archive-smoke-") as temporary:
        root = Path(temporary)
        archive, digest = snapshot_artifact(
            source, root, manifest_sha256=os.environ.get("VALIDATED_MANIFEST_SHA256")
        )
        binary = extract_binary(
            archive, root / "unpacked", "hoimin.exe" if os.name == "nt" else "hoimin"
        )
        with binary.open("rb") as stream:
            binary_digest = hashlib.file_digest(stream, "sha256").hexdigest()
        evidence = {
            "archive": archive.name,
            "sha256": digest,
            "binary_sha256": binary_digest,
            "version": version,
            "system": platform.platform(),
            "machine": platform.machine(),
            "python": platform.python_version(),
            "libc": platform.libc_ver(),
        }
        if sys.platform.startswith("linux"):
            abi = run(
                ["readelf", "--version-info", str(binary)],
                cwd=root,
                env=isolated_environment(os.environ),
            ).stdout
            symbols = {
                (int(major), int(minor))
                for major, minor in re.findall(r"GLIBC_(\d+)\.(\d+)", abi)
            }
            assert symbols, abi
            assert max(symbols) <= (2, 35), abi
            evidence["glibc_symbols"] = sorted(symbols)
        exercise_cli(binary, Path(sys.executable), root / "project", version)
        Path(os.environ["SMOKE_REPORT"]).write_text(
            json.dumps(evidence, indent=2) + "\n", encoding="utf-8"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
