"""Conservative CI planning and strict validation of GitHub job results."""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
from collections.abc import Mapping
from pathlib import Path
from typing import TypeGuard

FORMAL = ("quint", "connect", "replay", "lean", "boundary")
CATEGORIES = ("python", "rust", "distribution", *FORMAL)
RUST = ("rust", "python", "boundary")
PACKAGING = ("python", "distribution")
RUST_BUILD = (*RUST, "connect", "replay", "distribution")
PATH_CATEGORIES = {
    "docs/user/reference/cli.md": ("rust",),
    "tools/docs_site.py": (),
    "tests/test_docs_site.py": (),
    "mkdocs.yml": (),
    ".github/workflows/documentation.yml": (),
    # Exercise every CI job on edits to the workflow. Release previews have
    # their own workflow and build inputs.
    ".github/workflows/ci.yml": ("python", "rust", *FORMAL),
    ".github/workflows/non-linux-ci.yml": ("python", "rust"),
    ".github/workflows/dependency-audit.yml": ("python",),
    ".github/workflows/release-maintenance.yml": ("python",),
    "tools/release_maintenance.py": ("python",),
    "tools/ci_metrics.py": ("python",),
    "tools/knowledge_references.py": ("python",),
    "tools/workflow_lint.py": ("python",),
    "package-lock.json": ("python",),
    "package.json": ("python",),
    "renovate.json": ("python",),
    "deny.toml": ("python",),
    "LICENSE": ("distribution",),
    "README.md": ("distribution",),
    "formal/HoiminOracle/tools/lean_resource_guard.py": (
        "quint",
        "connect",
        "lean",
        "boundary",
        "python",
    ),
    "tools/verify_quint.py": ("python", "quint", "lean"),
    "tools/verify_quint_connect.py": ("python", "connect"),
    "Cargo.toml": RUST_BUILD,
    "Cargo.lock": RUST_BUILD,
    "rust-toolchain.toml": RUST_BUILD,
    "pyproject.toml": (*RUST, "distribution"),
    "uv.lock": (*RUST, "distribution"),
    "tools/boundary_contracts.py": ("python", "boundary"),
    "tests/test_boundary_contracts.py": ("python", "boundary"),
    "tools/ci_fuzz.py": RUST,
    "tools/performance_shapes.py": RUST,
    "tools/hypothesmith_corpus.py": RUST,
    "tools/sbom.py": PACKAGING,
    "tools/capture_sbom.py": PACKAGING,
    "tools/github_release_tag.py": PACKAGING,
    "tools/wheel_metadata.py": PACKAGING,
    "tools/cargo_lock_recovery.py": PACKAGING,
    "tools/directory_lock.py": PACKAGING,
    "tests/wheel_smoke.py": PACKAGING,
    "tests/archive_smoke.py": PACKAGING,
    ".github/workflows/release.yml": PACKAGING,
}
PREFIX_CATEGORIES = {
    "docs/user/reference/json-schema/": (*RUST, "distribution"),
    "skills/": ("python",),
    "formal/HoiminOracle/": ("lean", "rust", "boundary"),
    "formal/quint/counterexamples/": ("quint", "lean"),
    "vendor/itf/": ("connect",),
    ".cargo/": RUST_BUILD,
    "tests/fixtures/": RUST,
    "fuzz/": RUST,
    "tools/release": PACKAGING,
    "tools/pypi": PACKAGING,
    "tools/schemas/": PACKAGING,
}


def classify(paths: list[str]) -> dict[str, bool]:
    flags = dict.fromkeys(CATEGORIES, False)
    for path in paths:
        for category in categories_for(path):
            flags[category] = True
    return flags


def quint_categories(path: str) -> tuple[str, ...]:  # noqa: PLR0911
    if path.startswith("formal/quint/connect/"):
        return ("connect",)
    if path.startswith("formal/quint/traces/"):
        # The Rust suites and Lean generators also consume committed histories.
        return ("quint", "replay", "lean", "rust", "boundary")
    if path.endswith(".qnt"):
        name = Path(path).stem
        if name in {
            "budget",
            "budget_connect",
            "disk_observation",
            "workers",
            "report_archive",
            "report_archive_connect",
            "report_archive_profile",
        }:
            return ("quint", "connect")
        if name in {
            "report_publication",
            "report_staging_budget",
            "report_export",
            "release_assembly_recovery",
            "release_assembly_recovery_graph",
            "release_legacy_checksum",
            "release_legacy_checksum_cases",
        }:
            return ("quint", "lean")
        return ("quint",)
    if path.endswith(("package.json", "package-lock.json")):
        return ("quint", "connect", "lean")
    if path.endswith(("tlc.json", "tlc-512m.json")):
        return ("quint",)
    if path.endswith("check-report-graphs.sh"):
        return ("lean",)
    return CATEGORIES


def rust_categories(path: str) -> tuple[str, ...]:
    if path.endswith(("/Cargo.toml", "/Cargo.lock", "/build.rs")):
        return RUST_BUILD
    if path.startswith(("crates/hoimin-core/", "vendor/rstest_macros/")):
        return (*RUST, "connect", "replay")
    if path.startswith(
        (
            "crates/hoimin-cli/src/progress/",
            "crates/hoimin-cli/tests/golden/events/",
        )
    ):
        return (*RUST, "connect")
    if path.startswith(
        (
            "crates/hoimin-cli/src/session/",
            "crates/hoimin-cli/src/shell",
            "crates/hoimin-cli/src/workspace/",
            "crates/hoimin-cli/tests/quint_",
        )
    ):
        return (*RUST, "replay")
    if path == "crates/hoimin-cli/src/lib.rs":
        return (*RUST, "connect", "replay")
    return RUST


def categories_for(path: str) -> tuple[str, ...]:  # noqa: PLR0911 -- explicit path taxonomy
    if path in PATH_CATEGORIES:
        return PATH_CATEGORIES[path]
    if path.endswith(".md") and (
        path == "CONTRIBUTING.md" or path.startswith(("docs/", "formal/"))
    ):
        return ()
    for prefix, categories in PREFIX_CATEGORIES.items():
        if path.startswith(prefix):
            return categories
    if path.startswith("formal/quint/"):
        return quint_categories(path)
    if path.startswith(("crates/", "vendor/")):
        return rust_categories(path)
    if path.startswith("tests/") and path.endswith(".py"):
        return ("python",)
    return CATEGORIES


def changed_paths(root: Path, base: str, head: str, *, merge_base: bool) -> list[str]:
    # Revision arguments come from event SHAs, never from branch names or shells.
    if any(not value or value.startswith("-") for value in (base, head)):
        msg = "Missing or invalid revision"
        raise ValueError(msg)
    git = shutil.which("git")
    if git is None:
        msg = "Git is required"
        raise FileNotFoundError(msg)
    result = subprocess.run(  # noqa: S603 -- resolved executable and argv, no shell
        [
            git,
            "-C",
            str(root),
            "diff",
            "--no-renames",
            "--name-only",
            "-z",
            f"{base}{'...' if merge_base else '..'}{head}",
            "--",
        ],
        check=True,
        capture_output=True,
        timeout=60,
    )
    return [os.fsdecode(path) for path in result.stdout.split(b"\0") if path]


def plan(root: Path, event_name: str, event: dict[str, object]) -> dict[str, bool]:
    try:
        if event_name == "schedule":
            return {name: name in FORMAL for name in CATEGORIES}
        if event_name == "pull_request":
            pr = object_mapping(event["pull_request"])
            base = object_mapping(pr["base"])["sha"]
            head = object_mapping(pr["head"])["sha"]
        elif event_name == "merge_group":
            group = object_mapping(event["merge_group"])
            base, head = group["base_sha"], group["head_sha"]
        elif event_name == "push":
            base, head = event["before"], event["after"]
        else:
            return dict.fromkeys(CATEGORIES, True)
        return classify(
            changed_paths(
                root,
                revision(base),
                revision(head),
                merge_base=event_name == "pull_request",
            )
        )
    except (
        KeyError,
        TypeError,
        ValueError,
        OSError,
        subprocess.SubprocessError,
    ) as error:
        print(f"CI diff unavailable; selecting all checks: {error}", file=sys.stderr)  # noqa: T201 -- CLI output contract
        return dict.fromkeys(CATEGORIES, True)


def selected_jobs(flags: dict[str, bool]) -> dict[str, bool]:
    return {
        "quality": True,
        "workflow-lint": True,
        "rust": flags["rust"],
        "rust-shuffle": flags["rust"],
        "contracts": flags["rust"],
        "core-dependency-purity": flags["rust"],
        "linux-best-effort": flags["rust"],
        "fuzz": flags["rust"],
        "lean-audit": flags["lean"],
        "quint": flags["quint"],
        "quint-connect": flags["connect"],
        "quint-replay": flags["replay"],
        "boundary-contracts": flags["boundary"],
        "wheel-smoke": flags["distribution"] or flags["python"],
    }


def revision(value: object) -> str:
    if not isinstance(value, str):
        raise TypeError
    return value


def is_object_mapping(value: object) -> TypeGuard[dict[str, object]]:
    return isinstance(value, dict) and all(isinstance(key, str) for key in value)


def object_mapping(value: object) -> dict[str, object]:
    if not is_object_mapping(value):
        raise TypeError
    return dict(value)


def aggregate(needs: Mapping[str, object]) -> list[str]:
    try:
        changes = object_mapping(needs["changes"])
        if changes["result"] != "success":
            return ["changes did not succeed"]
        outputs = object_mapping(changes["outputs"])
        if any(outputs.get(key) not in {"true", "false"} for key in CATEGORIES):
            return ["changes outputs are missing or invalid"]
        flags = {key: outputs[key] == "true" for key in CATEGORIES}
        expected = selected_jobs(flags)
        errors = []
        for job, required in expected.items():
            result = object_mapping(needs.get(job, {})).get("result")
            allowed = {"success"} if required else {"success", "skipped"}
            if result not in allowed:
                errors.append(f"{job}: expected {sorted(allowed)}, got {result!r}")
    except KeyError, TypeError, ValueError:
        return ["Malformed CI results"]
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("plan", "aggregate"))
    args = parser.parse_args()
    if args.command == "aggregate":
        try:
            errors = aggregate(object_mapping(json.load(sys.stdin)))
        except ValueError, TypeError:
            errors = ["Malformed CI results JSON"]
        print("\n".join(errors) if errors else "All required CI jobs succeeded")  # noqa: T201 -- CLI output contract
        return int(bool(errors))
    event_name = os.environ.get("GITHUB_EVENT_NAME", "workflow_dispatch")
    try:
        event = object_mapping(
            json.loads(
                Path(os.environ["GITHUB_EVENT_PATH"]).read_text(encoding="utf-8")
            )
        )
        flags = plan(Path.cwd(), event_name, event)
    except KeyError, OSError, ValueError, TypeError:
        flags = dict.fromkeys(CATEGORIES, True)
    cgroup = (
        event_name == "push"
        and os.environ.get("GITHUB_REF") == "refs/heads/main"
        and os.environ.get("CI_CGROUP") == "true"
        and flags["rust"]
    )
    outputs = flags | {"cgroup": cgroup}
    print(json.dumps(outputs, sort_keys=True))  # noqa: T201 -- CLI output contract
    if bool(output := os.environ.get("GITHUB_OUTPUT")):
        with Path(output).open("a", encoding="utf-8") as stream:
            stream.writelines(
                f"{key}={str(value).lower()}\n" for key, value in outputs.items()
            )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
