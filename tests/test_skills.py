from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
SKILLS = {
    "hoimin-mutation-testing": {
        "description": (
            "Use when developing or changing Python code and automated "
            "tests, and hoimin mutation testing can expose missing "
            "behavioral coverage."
        ),
        "required_blocks": (
            (
                "Exclude dependency source and generated boilerplate from the "
                "target. Apply the\n"
                "same scope check to project code that uses a dependency."
            ),
            (
                "1. Inspect changed production Python files, their tests, and "
                "the normal test command. Identify\n"
                "   the project requirements in scope and select the production "
                "code that enforces them."
            ),
            (
                "2. Run the normal test command. Stop and repair or report a "
                "failure before planning."
            ),
            (
                "3. Create a temporary directory outside the repository. Keep "
                "the root, selector, profile,\n"
                "   operators, limits, test argv, and fingerprint inputs "
                "unchanged for every verify that consumes\n"
                "   its plan."
            ),
            (
                "hoimin plan --root . --source <dir> --changed --profile "
                "focused \\\n"
                "  --jobs 1 --max-workspace-size 8GiB --min-free-space 10GiB \\\n"
                "  --fingerprint-include pyproject.toml -- python -m pytest -q "
                '> "$plan_path"'
            ),
            (
                "`plan` always writes one JSON document to standard output and "
                "diagnostics to standard error;\n"
                "do not pass `--format` to `plan`."
            ),
            (
                "Leave candidates outside that scope unselected, even if they "
                "rank\n"
                "highly. Pass the exact ID of a selected candidate to `verify`."
            ),
            (
                "Everything after `--` in `plan` remains the normal test "
                "command's native argv; do not turn it\n"
                "into a shell command string. `plan` runs no baseline, test "
                "command, worker copy, or session.\n"
                "Each `verify` runs a fresh baseline and never reuses a "
                "session."
            ),
            (
                "- `verify` exit 0 means the selected candidates completed,"
                " including when candidates survived.\n"
                "  Read the report's statuses and counts to choose the next"
                " improvement. Exit 3 means the fresh\n"
                "  baseline failed. Exit 4 is incomplete; exit 130 is cancelled."
                " For exits 2, 3, 4, or 130, stop\n"
                "  and diagnose before changing tests."
            ),
            (
                "- A `plan.source.changed` or `plan.fingerprint_input.changed` "
                "rejection means the manifest is\n"
                "  stale. Regenerate it before any further verify. Also replan "
                "when selector, operators, profile,\n"
                "  limits, or test argv must change."
            ),
        ),
    },
    "hoimin-mutation-improvement": {
        "description": (
            "Use when iterating on hoimin mutation-test survivors and test "
            "improvements until the current target's progress is saturated "
            "or complete."
        ),
        "required_blocks": (
            (
                "Skip candidates whose effects are confined to a dependency's "
                "own behavior.\n"
                "Record the reason and preserve any existing execution status."
            ),
            (
                "1. Keep `PLAN.json` and verify reports in a temporary "
                "directory outside the repository."
            ),
            (
                "2. Keep the plan's root, selector, profile, operators, limits,"
                " fingerprint inputs, and test argv\n"
                "   unchanged while improving tests. Test-only changes are "
                "expected: every verify still runs a\n"
                "   fresh baseline with those new tests."
            ),
            (
                "3. Discard and regenerate the plan before verify if production"
                " target source or a fingerprint\n"
                "   input changes. Also replan before changing selector, "
                "operators, profile, limits, or test argv."
            ),
            (
                "1. Before running `verify`, inspect the candidate's original "
                "expression, replacement,\n"
                "   symbol, and line in `PLAN.json`. Identify the project "
                "requirement it could violate."
            ),
            (
                "2. If it survives, check the affected project requirement "
                "and its existing coverage.\n"
                "   For a justified gap, add or strengthen the smallest "
                "behavioral test that observes the affected\n"
                "   behavior. Avoid implementation-detail mocks, unrelated tests, or "
                "production changes made only\n"
                "   to kill the mutant."
            ),
            (
                "3. Run the normal test command. If it fails, repair or report "
                "that failure before verifying again."
            ),
            (
                "4. Reverify the same candidate. Confirm that the test passes "
                "on the original and\n"
                "   detects the mutant for the intended behavioral reason. "
                "A completed killed result\n"
                "   without that reason is insufficient evidence of a useful "
                "improvement. Investigate\n"
                "   a remaining survivor only within the agreed budget; a "
                "baseline failure, incomplete\n"
                "   run, cancellation, or error stops the loop for diagnosis."
            ),
            (
                "Use `hoimin progress` only when every supplied "
                "report covers the identical candidate-ID set.\n"
                "Do not use arbitrary one-candidate or changing-subset verify "
                "reports to infer\n"
                "improvement, stalls, or saturation. When a planned candidate "
                "remains unverified, say so. When\n"
                "`PLAN.json` was truncated, also say that candidates outside "
                "its retained partial set were never\n"
                "enumerated."
            ),
            (
                "State the production target, test argv, plan profile and "
                "fingerprint inputs, selected candidate\n"
                "IDs, each candidate's final status, tests added or "
                "strengthened, any replan reason, and unverified\n"
                "or truncated-away candidates with their rationale."
            ),
        ),
    },
}


REQUIRED_DISK_SAFETY_PHRASES = {
    "hoimin-mutation-testing": (
        "--jobs 1",
        "--max-workspace-size 8GiB",
        "--min-free-space 10GiB",
        "Stop before `plan` or `verify`",
        "Remove only that exact temporary directory",
        "trap cleanup_temp_dir EXIT",
        "trap 'exit 130' INT",
    ),
    "hoimin-mutation-improvement": (
        "--jobs 1",
        "--max-workspace-size 8GiB",
        "--min-free-space 10GiB",
        "Stop before `verify`",
        "Remove only that exact temporary directory",
    ),
}


@pytest.mark.parametrize(
    ("name", "phrase"),
    [
        (name, phrase)
        for name, phrases in REQUIRED_DISK_SAFETY_PHRASES.items()
        for phrase in phrases
    ],
)
def test_mutation_skills_require_disk_safe_execution(name: str, phrase: str) -> None:
    skill = ROOT / "skills" / name / "SKILL.md"

    assert phrase in skill.read_text(encoding="utf-8")


def test_macos_memory_policy_is_documented() -> None:
    usage = (ROOT / "docs/user/guides/usage.md").read_text(encoding="utf-8")

    assert "--max-memory" in usage
    assert "not enforced" in usage


def test_macos_memory_policy_is_documented_in_skills() -> None:
    skill = ROOT / "skills" / "hoimin-mutation-testing" / "SKILL.md"

    assert "--allow-best-effort-memory" in skill.read_text(encoding="utf-8")


@pytest.mark.parametrize("name", SKILLS)
def test_distributable_skill_frontmatter(name: str) -> None:
    contract = SKILLS[name]
    skill = ROOT / "skills" / name / "SKILL.md"

    lines = skill.read_text(encoding="utf-8").splitlines()

    closing = lines.index("---", 1)
    frontmatter = dict(line.split(": ", 1) for line in lines[1:closing])

    assert len(lines) >= 4
    assert lines[0] == "---"
    assert frontmatter == {
        "name": name,
        "description": contract["description"],
        "license": "Elastic-2.0",
    }
    assert frontmatter["description"].startswith("Use when")


@pytest.mark.parametrize("name", SKILLS)
def test_distributable_skill_includes_repository_license(name: str) -> None:
    license_path = ROOT / "skills" / name / "LICENSE"
    expected = (ROOT / "LICENSE").read_text(encoding="utf-8")

    license_text = license_path.read_text(encoding="utf-8")

    assert license_text == expected


@pytest.mark.parametrize(
    ("name", "block"),
    [
        (name, block)
        for name, contract in SKILLS.items()
        for block in contract["required_blocks"]
    ],
)
def test_skill_required_workflows(name: str, block: str) -> None:
    skill = ROOT / "skills" / name / "SKILL.md"
    lines = skill.read_text(encoding="utf-8").splitlines()
    closing = lines.index("---", 1)
    body = "\n".join(lines[closing + 1 :])

    assert block in body


@pytest.mark.parametrize("name", SKILLS)
def test_execution_examples_use_jsonl_without_format_selection(name: str) -> None:
    body = (ROOT / "skills" / name / "SKILL.md").read_text(encoding="utf-8")
    verify = next(
        line for line in body.splitlines() if line.startswith("hoimin verify ")
    )

    assert "--format" not in verify
    assert '--report-out "$temp_dir/verify-001.jsonl.zst"' in body
    assert "schema-10 JSONL" in body
