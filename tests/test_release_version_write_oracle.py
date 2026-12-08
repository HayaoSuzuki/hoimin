from __future__ import annotations

import errno
import json
from contextlib import ExitStack
from dataclasses import dataclass, field
from pathlib import Path
from typing import NotRequired, TypedDict
from unittest.mock import patch

import pytest

from tools import release

ROOT = Path(__file__).resolve().parents[1]
READ_PLAN = (
    ("workspace", "Cargo.toml"),
    ("project", "pyproject.toml"),
    ("cli", "Cargo.lock"),
    ("budget_math", "Cargo.lock"),
    ("core", "Cargo.lock"),
    ("python", "Cargo.lock"),
    ("lock_project", "uv.lock"),
)
FILES = ("Cargo.toml", "pyproject.toml", "Cargo.lock", "uv.lock")
HEADERS = {
    "workspace": "[workspace.package]",
    "project": '[project]\nname = "hoimin"',
    "cli": '[[package]]\nname = "hoimin-cli"',
    "budget_math": '[[package]]\nname = "hoimin-budget-math"',
    "core": '[[package]]\nname = "hoimin-core"',
    "python": '[[package]]\nname = "hoimin-python"',
    "lock_project": '[[package]]\nname = "hoimin"',
}
TRAILER = '# Existing unrelated metadata\nother-version = "0.16.0"\n'
PREFIX = b"["


class Row(TypedDict):
    target: str
    version: str
    adjacent: bool
    in_literal: bool


class Contents(TypedDict, total=False):
    kind: str
    crlf: bool
    rows: list[Row]
    trailing_data: bool


class Expected(TypedDict):
    disk: dict[str, Contents]
    reads: list[str]
    writes: list[str]
    result: str


class Fixture(TypedDict):
    schema: int
    mode: str
    id: str
    version: str
    initial: dict[str, Contents]
    read_overrides: dict[str, Contents]
    transfers: dict[str, str]
    shared_paths: NotRequired[dict[str, str]]
    expected: Expected
    retry_expected: Expected | None


class WriteError(OSError):
    """The scripted write reported an error at the selected file."""


def cases() -> list[object]:
    path = ROOT / "formal/HoiminOracle/corpus/release-version-write.jsonl"
    rows = [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()]
    return [pytest.param(row, id=row["id"]) for row in rows]


def render_row(row: Row) -> str:
    separator = "\n" if row["adjacent"] else "\n# existing comment between keys\n"
    text = HEADERS[row["target"]] + separator + f'version = "{row["version"]}"\n'
    if row["in_literal"]:
        return "existing-note = '''\n" + text + "'''\n\n"
    return text + "\n"


def render(contents: Contents) -> bytes | None:
    if contents["kind"] != "document":
        return {"fragment": PREFIX, "absent": None, "invalid_utf8": b"\xff"}[
            contents["kind"]
        ]
    text = "".join(map(render_row, contents["rows"]))
    if contents["trailing_data"]:
        text += TRAILER
    if contents["crlf"]:
        text = text.replace("\n", "\r\n")
    return text.encode("utf-8")


@dataclass
class Replay:
    root: Path
    overrides: dict[str, Contents]
    transfers: dict[str, str]
    reads: list[str] = field(default_factory=list)
    writes: list[str] = field(default_factory=list)

    def run(self, version: str) -> str:
        read_text = Path.read_text
        write_text = Path.write_text

        def read_at_edit(path: Path, *, encoding: str) -> str:
            edit, filename = READ_PLAN[len(self.reads)]
            assert path == self.root / filename
            self.reads.append(edit)
            if edit not in self.overrides:
                return read_text(path, encoding=encoding)
            content = render(self.overrides[edit])
            if content is None:
                msg = "scripted unavailable read"
                raise FileNotFoundError(errno.ENOENT, msg, path)
            return content.decode(encoding).replace("\r\n", "\n")

        def write_with_fault(
            path: Path, text: str, *, encoding: str, newline: str | None = None
        ) -> int:
            assert path.parent == self.root
            assert path.name in FILES
            self.writes.append(path.name)
            transfer = self.transfers.get(path.name, "saved")
            if transfer == "refused":
                msg = path.name
                raise WriteError(msg)
            payload = payload_before_fault(transfer, text)
            length = write_text(
                path,
                payload,
                encoding=encoding,
                newline="\r\n" if newline is None else newline,
            )
            if transfer != "saved":
                msg = path.name
                raise WriteError(msg)
            return length

        with ExitStack() as mocks:
            mocks.enter_context(
                patch.object(Path, "read_text", autospec=True, side_effect=read_at_edit)
            )
            mocks.enter_context(
                patch.object(
                    Path, "write_text", autospec=True, side_effect=write_with_fault
                )
            )
            try:
                release.set_version(self.root, version)
            except (OSError, ValueError) as error:
                return self.classify(error)
        return "updated"

    def classify(self, error: OSError | ValueError) -> str:
        if isinstance(error, WriteError):
            return f"write_failed:{error}"
        if str(error).startswith("invalid release version:"):
            return "invalid_version"
        edit, filename = READ_PLAN[len(self.reads) - 1]
        if isinstance(error, FileNotFoundError) and error.filename is not None:
            assert Path(error.filename) == self.root / filename
            return f"missing_file:{filename}"
        if isinstance(error, UnicodeDecodeError):
            return f"invalid_encoding:{filename}"
        if str(error) == f"expected exactly one package version in {filename}":
            return f"wrong_count:{edit}"
        raise error


def payload_before_fault(transfer: str, text: str) -> str:
    if transfer == "truncated":
        return ""
    if transfer == "wrote_prefix":
        assert text.startswith(PREFIX.decode("utf-8"))
        return text[: len(PREFIX)]
    if transfer == "lost_trailing_data":
        assert text.endswith(TRAILER)
        return text.removesuffix(TRAILER)
    assert transfer in {"saved", "saved_then_failed"}
    return text


def compare(replay: Replay, result: str, expected: Expected) -> None:
    assert result == expected["result"]
    assert replay.reads == expected["reads"]
    assert replay.writes == expected["writes"]
    for filename in FILES:
        path = replay.root / filename
        wanted = render(expected["disk"][filename])
        if wanted is None:
            assert not path.exists()
        else:
            assert path.read_bytes() == wanted


def materialize_initial_files(root: Path, fixture: Fixture) -> None:
    shared_paths = fixture.get("shared_paths", {})
    for filename in FILES:
        if filename in shared_paths:
            continue
        payload = render(fixture["initial"][filename])
        if payload is not None:
            (root / filename).write_bytes(payload)
    for filename, representative in shared_paths.items():
        assert fixture["initial"][filename] == fixture["initial"][representative]
        path = root / filename
        target = root / representative
        path.hardlink_to(target)
        assert path.samefile(target)


@pytest.mark.parametrize("fixture", cases())
def test_release_version_write_matches_lean(tmp_path: Path, fixture: Fixture) -> None:
    assert fixture["schema"] == 1
    assert fixture["mode"] == "internal-fixture"
    materialize_initial_files(tmp_path, fixture)
    replay = Replay(tmp_path, fixture["read_overrides"], fixture["transfers"])
    first = replay.run(fixture["version"])
    compare(replay, first, fixture["expected"])
    if fixture["retry_expected"] is not None:
        retry = Replay(tmp_path, {}, {})
        retry_result = retry.run(fixture["version"])
        compare(retry, retry_result, fixture["retry_expected"])
    for filename, representative in fixture.get("shared_paths", {}).items():
        assert (tmp_path / filename).samefile(tmp_path / representative)
