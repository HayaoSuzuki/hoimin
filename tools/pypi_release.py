"""Validate published GitHub Release wheels before staging a PyPI upload."""

from __future__ import annotations

import argparse
import codecs
import hashlib
import json
import re
import tomllib
import zipfile
from collections.abc import Callable, Generator, Iterable, Iterator
from contextlib import contextmanager
from io import TextIOWrapper
from pathlib import Path
from typing import IO

from tools import pypi_staging
from tools.directory_lock import directory_lock
from tools.pypi_staging import copy_draft_file
from tools.release_file import digest_release_file as sha256
from tools.release_file import open_release_file
from tools.release_policy import RELEASE_PLATFORMS, SEMVER
from tools.release_staging import (
    StageIdentity,
    claim_directory_stage,
    create_marked_draft,
    draft_receipt,
    hold_leased_parent,
    require_directory_identity,
)
from tools.release_staging import install_new_directory as _install_new_directory
from tools.release_staging import require_unused_output as _require_unused_output
from tools.wheel_metadata import read_metadata

ROOT = Path(__file__).resolve().parents[1]
LICENSE_FILES = (
    "LICENSE",
    "vendor/ruff_python_parser/LICENSE",
    "licenses/zstandard.txt",
)
LICENSE_READ_CHUNK = 64 * 1024
MANIFEST_READ_CHUNK = 64 * 1024
_MANIFEST_LINE_BREAK = re.compile(r"\r\n|[\n\v\f\r\x1c-\x1e\x85\u2028\u2029]")
_MANIFEST_ROW = re.compile(r"([0-9a-f]{64})  ([A-Za-z0-9_.-]+)")


def release_wheel_names(tag: str) -> set[str]:
    if re.fullmatch("v" + SEMVER, tag) is None:
        msg = f"expected stable vMAJOR.MINOR.PATCH tag, got {tag!r}"
        raise ValueError(msg)
    return {
        f"hoimin-{tag[1:]}-py3-none-{platform.published_wheel_tag}.whl"
        for platform in RELEASE_PLATFORMS
    }


def license_matches(stream: IO[bytes], reference: bytes) -> bool:
    """Compare the wheel license with the checkout copy, normalizing CRLF."""
    expected = reference.replace(b"\r\n", b"\n")
    offset = 0
    pending_cr = False
    matched = True
    while chunk := stream.read(LICENSE_READ_CHUNK):
        # Keep reading after a mismatch so the ZIP stream checks the CRC.
        if not matched:
            continue
        if pending_cr:
            chunk = b"\r" + chunk
        pending_cr = chunk.endswith(b"\r")
        if pending_cr:
            chunk = chunk[:-1]
        normalized = chunk.replace(b"\r\n", b"\n")
        matched = expected.startswith(normalized, offset)
        offset += len(normalized)
    return (
        matched
        and offset + int(pending_cr) == len(expected)
        and (not pending_cr or expected.endswith(b"\r"))
    )


def validate_wheel(wheel: Path, version: str) -> None:
    with (
        open_release_file(ROOT / "pyproject.toml") as project_source,
        TextIOWrapper(project_source, encoding="utf-8") as document,
    ):
        project = tomllib.loads(document.read())["project"]
    prefix = f"hoimin-{version}.dist-info/"
    with open_release_file(wheel) as source, zipfile.ZipFile(source) as archive:
        names = archive.namelist()
        metadata_files = [
            name for name in names if name.endswith(".dist-info/METADATA")
        ]
        if metadata_files != [prefix + "METADATA"] or len(names) != len(set(names)):
            msg = f"ambiguous wheel metadata: {wheel.name}"
            raise ValueError(msg)
        metadata = read_metadata(archive, metadata_files[0])
        expected = {
            "Name": "hoimin",
            "Version": version,
            "Requires-Python": project["requires-python"],
            "License-Expression": "Elastic-2.0",
        }
        for field, value in expected.items():
            expected_value = value
            actual = metadata.get_all(field, [])
            if field == "Requires-Python":
                expected_value = ",".join(sorted(value.replace(" ", "").split(",")))
                actual = [
                    ",".join(sorted(item.replace(" ", "").split(",")))
                    for item in actual
                ]
            if actual != [expected_value]:
                msg = f"unexpected {field} in {wheel.name}"
                raise ValueError(msg)
        if metadata.get_all("Requires-Dist") is not None:
            msg = f"unexpected Requires-Dist in {wheel.name}"
            raise ValueError(msg)
        if set(metadata.get_all("License-File", [])) != set(LICENSE_FILES):
            msg = f"missing license declarations in {wheel.name}"
            raise ValueError(msg)
        for name in LICENSE_FILES:
            # Windows checkouts can package CRLF; compare text without rewriting wheels.
            with (
                archive.open(prefix + "licenses/" + name) as stream,
                open_release_file(ROOT / name) as reference,
            ):
                matching = license_matches(stream, reference.read())
            if not matching:
                msg = f"unexpected license text in {wheel.name}: {name}"
                raise ValueError(msg)


@contextmanager
def new_staging_output(
    output: Path, *, approved: dict[str, str]
) -> Generator[tuple[Path, bytes]]:
    output.parent.mkdir(parents=True, exist_ok=True)
    stage = pypi_staging.stage_path(output)
    with (
        directory_lock(output.parent) as lease,
        hold_leased_parent(output.parent, lease),
    ):
        parent_fd = lease.descriptor
        pypi_staging.discard_stage(stage, parent_fd=parent_fd)
        lease.require_current(output.parent)
        _require_unused_output(output, parent_fd=parent_fd)
        claim = claim_directory_stage(
            stage, purpose="PyPI staging", parent_fd=parent_fd
        )
        try:
            lease.require_current(output.parent)
            draft, identity = create_marked_draft(
                stage,
                pypi_staging.MARKER,
                claim.directory,
                purpose="PyPI",
                parent_fd=parent_fd,
            )
            claim = StageIdentity(claim.directory, identity)
            yield draft, draft_receipt(identity)
            lease.require_current(output.parent)
            _install_new_directory(
                draft,
                output,
                expected_source=identity,
                expected_stage=claim.directory,
                parent_fd=parent_fd,
            )
            require_directory_identity(
                output, identity, purpose="published PyPI", directory_fd=parent_fd
            )
            pypi_staging.verify_published_files(
                output, approved, identity=identity, parent_fd=parent_fd
            )
            require_directory_identity(
                output, identity, purpose="published PyPI", directory_fd=parent_fd
            )
            lease.require_current(output.parent)
        finally:
            pypi_staging.discard_stage(stage, claim=claim, parent_fd=parent_fd)


def _manifest_lines(chunks: Iterable[str]) -> Iterator[str]:
    """Frame decoded text using the same line boundaries as str.splitlines()."""
    fragments: list[str] = []
    after_cr = False
    for decoded in chunks:
        if not decoded:
            continue
        chunk = decoded[1:] if after_cr and decoded.startswith("\n") else decoded
        after_cr = chunk.endswith("\r")
        start = 0
        for delimiter in _MANIFEST_LINE_BREAK.finditer(chunk):
            fragments.append(chunk[start : delimiter.start()])
            yield "".join(fragments)
            fragments.clear()
            start = delimiter.end()
        if start < len(chunk):
            fragments.append(chunk[start:])
    if fragments:
        yield "".join(fragments)


def _decoded_manifest(
    stream: IO[bytes], hash_chunk: Callable[[bytes], None]
) -> Iterator[str]:
    decoder = codecs.getincrementaldecoder("utf-8")()
    decode_error: UnicodeDecodeError | None = None
    while raw := stream.read(MANIFEST_READ_CHUNK):
        hash_chunk(raw)
        if decode_error is None:
            try:
                yield decoder.decode(raw)
            except UnicodeDecodeError as error:
                decode_error = error
    if decode_error is not None:
        raise decode_error
    yield decoder.decode(b"", final=True)


def _collect_wheel_checksums(lines: Iterable[str]) -> dict[str, str] | None:
    seen: set[str] = set()
    checksums: dict[str, str] = {}
    for line in lines:
        match = _MANIFEST_ROW.fullmatch(line)
        if match is None or match[2] in seen:
            return None
        name = match[2]
        seen.add(name)
        if name.endswith(".whl"):
            checksums[name] = match[1]
    return checksums


def read_wheel_checksums(
    stream: IO[bytes], expected_digest: str | None
) -> dict[str, str]:
    """Validate every manifest row and retain the wheel checksums."""
    digest = hashlib.sha256()
    chunks = _decoded_manifest(stream, digest.update)
    checksums: dict[str, str] | None = None
    decode_error: UnicodeDecodeError | None = None
    try:
        checksums = _collect_wheel_checksums(_manifest_lines(chunks))
        if checksums is None:
            # A digest or UTF-8 error anywhere in the input takes precedence.
            for _ in chunks:
                pass
    except UnicodeDecodeError as error:
        decode_error = error
    if expected_digest is not None and digest.hexdigest() != expected_digest:
        msg = "SHA256SUMS differs from the published release manifest"
        raise ValueError(msg)
    if decode_error is not None:
        raise decode_error
    if checksums is None:
        msg = "invalid or duplicate SHA256SUMS entry"
        raise ValueError(msg)
    return checksums


def prepare_wheels(
    tag: str,
    release_json: Path,
    assets: Path,
    output: Path,
    *,
    expected_manifest_sha256: str | None = None,
) -> dict[str, str]:
    """Stage the verified wheels and return their digests from SHA256SUMS."""
    expected_wheels = release_wheel_names(tag)
    with open_release_file(release_json) as source, TextIOWrapper(source) as document:
        state = json.load(document)
    if (
        state.get("tagName") != tag
        or state.get("isDraft") is not False
        or state.get("isPrerelease") is not False
    ):
        msg = "expected a matching published, non-prerelease GitHub Release"
        raise ValueError(msg)
    version = tag[1:]
    wheels = sorted(assets.glob("*.whl"))
    if {wheel.name for wheel in wheels} != expected_wheels:
        msg = "expected exactly one Windows, manylinux and macOS wheel for the tag"
        raise ValueError(msg)
    with open_release_file(assets / "SHA256SUMS") as manifest:
        checksums = read_wheel_checksums(manifest, expected_manifest_sha256)
    if checksums.keys() != expected_wheels:
        msg = "SHA256SUMS wheel entries do not match the downloaded wheels"
        raise ValueError(msg)
    approved = {wheel.name: checksums[wheel.name] for wheel in wheels}
    for wheel in wheels:
        if approved[wheel.name] != sha256(wheel):
            msg = f"checksum mismatch: {wheel.name}"
            raise ValueError(msg)
        validate_wheel(wheel, version)
    # Stage nothing until every wheel passes; reject a reused output directory.
    with new_staging_output(output, approved=approved) as (draft, receipt):
        for wheel in wheels:
            copy_draft_file(wheel, draft / wheel.name, receipt=receipt)
        _verify_copied_wheels(draft, approved, version)
    return approved


def _verify_copied_wheels(output: Path, approved: dict[str, str], version: str) -> None:
    for name, digest in approved.items():
        copied = output / name
        if sha256(copied) != digest:
            msg = f"staged wheel checksum mismatch: {name}"
            raise ValueError(msg)
        validate_wheel(copied, version)
    if pypi_staging.draft_entries(output) != approved.keys():
        msg = "staged wheel inventory does not match the approved release"
        raise ValueError(msg)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tag", required=True)
    parser.add_argument("--release-json", type=Path, required=True)
    parser.add_argument("--assets", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    prepare_wheels(args.tag, args.release_json, args.assets, args.output)


if __name__ == "__main__":
    main()
