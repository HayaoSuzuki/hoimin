from __future__ import annotations

import hashlib
import json
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path
from typing import TypedDict

import pytest
from test_release import release

from tools import capture_sbom
from tools.release_version import VERSION_FILES

ROOT = Path(__file__).resolve().parents[1]
VERSION = "1.2.3-dev.1172"
LATE_LOCK = b"lock written by surviving Cargo process\n"
FAKE_CARGO = """\
#!/bin/sh
case "$*" in
  'cyclonedx --version') printf '%s\\n' 'cargo-cyclonedx-cyclonedx 0.5.10' ;;
  'metadata '*) exit 0 ;;
  'cyclonedx '*)
    if [ "$SBOM_ROLE" = retry ]; then
      printf '%s\\n' '{"bomFormat":"CycloneDX","source":"retry"}' \
        > crates/hoimin-cli/hoimin-release-sbom.json
      exit 0
    fi
    printf '%s\\n' "$PWD" > "$SBOM_SIGNALS/workspace"
    touch "$SBOM_SIGNALS/started"
    attempts=0
    until [ -f "$SBOM_SIGNALS/resume" ]; do
      attempts=$((attempts+1))
      if [ "$attempts" -gt 120 ]; then exit 1; fi
      sleep 0.1
    done
    printf '%s\\n' 'lock written by surviving Cargo process' > Cargo.lock
    printf '%s\\n' '{"bomFormat":"CycloneDX"}' \
      > crates/hoimin-cli/hoimin-release-sbom.json
    touch "$SBOM_SIGNALS/finished" ;;
  '-vV') printf '%s\\n' 'rustc fixture' ;;
  *) exit 2 ;;
esac
"""


class Fixture(TypedDict):
    schema: int
    late_after_retry: bool
    checkout: str
    old_workspace: str
    checkout_sidecar: bool
    old_sidecar: bool
    report: str


def isolation_cases() -> list[object]:
    path = ROOT / "formal/HoiminOracle/corpus/sbom-capture.jsonl"
    rows = (json.loads(line) for line in path.read_text(encoding="utf-8").splitlines())
    return [
        pytest.param(row, id=row["id"])
        for row in rows
        if row["mode"] == "workspace-isolation"
    ]


def wait_for(path: Path) -> None:
    deadline = time.monotonic() + 8
    while not path.exists():
        if time.monotonic() >= deadline:
            pytest.fail(f"timed out waiting for {path}")
        time.sleep(0.02)


@pytest.mark.skipif(sys.platform == "win32", reason="Uses a POSIX Cargo fixture.")
@pytest.mark.parametrize("fixture", isolation_cases())
def test_surviving_cargo_cannot_overwrite_stamped_checkout(
    tmp_path: Path, fixture: Fixture
) -> None:
    assert fixture["schema"] == 1
    checkout = tmp_path / "checkout"
    checkout.mkdir()
    for name in VERSION_FILES:
        shutil.copyfile(ROOT / name, checkout / name)
    (checkout / "crates/hoimin-cli").mkdir(parents=True)
    signals = tmp_path / "signals"
    signals.mkdir()
    temporary = tmp_path / "scratch"
    temporary.mkdir()
    cargo = tmp_path / "cargo"
    cargo.write_text(FAKE_CARGO, encoding="utf-8")
    cargo.chmod(0o700)
    rustc = tmp_path / "rustc"
    rustc.write_text(FAKE_CARGO, encoding="utf-8")
    rustc.chmod(0o700)
    output = checkout / "capture.json"
    argv = [
        sys.executable,
        str(ROOT / "tools/capture_sbom.py"),
        "--root",
        str(checkout),
        "--target",
        "fixture",
        "--output",
        str(output),
    ]

    env = {
        **os.environ,
        "PATH": f"{tmp_path}{os.pathsep}{os.environ['PATH']}",
        "SBOM_SIGNALS": str(signals),
        "TMPDIR": str(temporary),
    }

    def retry() -> None:
        resumed = subprocess.run(  # noqa: S603 -- Test-owned Cargo and checkout.
            argv,
            env={**env, "SBOM_ROLE": "retry"},
            check=False,
            capture_output=True,
            text=True,
            timeout=10,
        )
        assert resumed.returncode == 0, resumed.stderr

    with subprocess.Popen(  # noqa: S603 -- Test-owned Cargo and checkout.
        argv, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
    ) as capture:
        try:
            wait_for(signals / "started")
            capture.kill()
            assert capture.wait(timeout=8) < 0
            stamped = release(checkout, "set-version", VERSION)
            assert stamped.returncode == 0, stamped.stderr
            stamped_bytes = (checkout / "Cargo.lock").read_bytes()
            assert not output.exists()
            if fixture["late_after_retry"]:
                retry()
        finally:
            (signals / "resume").touch()
            if capture.poll() is None:
                capture.kill()
                capture.wait(timeout=8)
        wait_for(signals / "finished")

    if not fixture["late_after_retry"]:
        retry()
    workspace = Path((signals / "workspace").read_text(encoding="utf-8").strip())
    assert workspace.resolve().is_relative_to(temporary.resolve())
    sidecar = Path("crates/hoimin-cli/hoimin-release-sbom.json")
    report = json.loads(output.read_bytes())
    assert (checkout / "Cargo.lock").read_bytes() == stamped_bytes
    assert (workspace / "Cargo.lock").read_bytes() == LATE_LOCK
    assert report["lock_sha256"] == hashlib.sha256(stamped_bytes).hexdigest()
    assert report["bom"]["source"] == "retry"
    assert (
        fixture["checkout"],
        fixture["report"],
        fixture["old_workspace"],
        fixture["checkout_sidecar"],
        fixture["old_sidecar"],
    ) == (
        "stamped",
        "stamped",
        "late",
        (checkout / sidecar).exists(),
        (workspace / sidecar).exists(),
    )


def test_private_workspace_refs_match_checkout(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    checkout = (tmp_path / "checkout with spaces").resolve()
    checkout.mkdir()
    (checkout / "Cargo.lock").write_bytes(b"fixture lock")
    (checkout / "crates/hoimin-cli").mkdir(parents=True)
    output = tmp_path / "raw.json"

    def cargo(workspace: Path, *args: str) -> str:
        if args == ("cargo", "cyclonedx", "--version"):
            return f"cargo-cyclonedx-cyclonedx {capture_sbom.GENERATOR_VERSION}"
        if args[:2] == ("cargo", "cyclonedx"):
            assert workspace != checkout
            ref = f"path+{workspace.as_uri()}/crates/hoimin-cli#1.2.3"
            sidecar = workspace / "crates/hoimin-cli/hoimin-release-sbom.json"
            sidecar.write_text(
                json.dumps(
                    {
                        "components": [{"bom-ref": ref}],
                        "dependencies": [
                            {"ref": ref, "dependsOn": ["pkg:cargo/serde@1.0.0"]}
                        ],
                    }
                ),
                encoding="utf-8",
            )
        return "rustc fixture"

    monkeypatch.setattr(capture_sbom, "run", cargo)
    capture_sbom.capture(checkout, "fixture", output)

    reloaded = json.loads(output.read_bytes())["bom"]
    expected = f"path+{checkout.as_uri()}/crates/hoimin-cli#1.2.3"
    assert reloaded["components"] == [{"bom-ref": expected}]
    assert reloaded["dependencies"] == [
        {"ref": expected, "dependsOn": ["pkg:cargo/serde@1.0.0"]}
    ]


def test_capture_discards_report_if_checkout_lock_changes(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    lock = tmp_path / "Cargo.lock"
    lock.write_bytes(b"before capture")
    (tmp_path / "crates/hoimin-cli").mkdir(parents=True)
    output = tmp_path / "raw.json"
    output.write_bytes(b"previous report")

    def cargo(workspace: Path, *args: str) -> str:
        if args == ("cargo", "cyclonedx", "--version"):
            return f"cargo-cyclonedx-cyclonedx {capture_sbom.GENERATOR_VERSION}"
        if args[:2] == ("cargo", "cyclonedx"):
            sidecar = workspace / "crates/hoimin-cli/hoimin-release-sbom.json"
            sidecar.write_bytes(b'{"bomFormat":"CycloneDX"}')
            lock.write_bytes(b"external edit")
        return "rustc fixture"

    monkeypatch.setattr(capture_sbom, "run", cargo)
    with pytest.raises(ValueError, match=r"checkout Cargo\.lock changed"):
        capture_sbom.capture(tmp_path, "fixture", output)

    assert lock.read_bytes() == b"external edit"
    assert output.read_bytes() == b"previous report"
