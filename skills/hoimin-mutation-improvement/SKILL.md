---
name: hoimin-mutation-improvement
license: Elastic-2.0
description: Use when iterating on hoimin mutation-test survivors and test improvements until the current target's progress is saturated or complete.
---

# Improve Python Tests with hoimin

Improve tests against explicitly selected planned candidates within an agreed local
resource budget. A surviving candidate is a lead to investigate, not proof of a
missing behavioral test. It does not justify changing production code only to make
a mutant fail. Humans resolve unclear requirements and review proposed changes.

## Decide whether a test change is justified

Before adding a test, identify an observable requirement from the specification,
documented API, or an agreed contract. The current implementation alone is not an
independent oracle. If the mutation is allowed by that contract, appears equivalent,
or cannot be assessed with the available evidence, retain the rationale and stop
work on that candidate. Ask the human to resolve material specification ambiguity.
An LLM assessment of equivalence is not a proof.

For code that uses Pydantic, attrs, dataclasses, or another framework or library,
apply the same criterion to what the project promises. Exercise a documented
Pydantic field constraint or project-defined validator through the project's
normal entry point and assert the promised behavior. Skip work on a candidate
that only changes incidental library behavior, such as a dataclass's generated
representation on an internal object with no representation guarantee. Record
the reason and retain any existing execution status.

When retained assessments are useful, use the CLI's `review` commands within the
authorized task, following the usage guide for identity and evidence rules. Keep
assessments separate from actual execution outcomes; they do not rewrite scores
or suppress candidates. Do not chase a target kill ratio or exhaust every survivor.

## Diagnose the test gap

Before changing a test, read the bundled [test-design guide](test-design.md).
Check existing unit, property and integration tests for the same requirement.
If another test already detects the candidate, record that coverage and its command;
do not count it as a new improvement. Before verifying with a broader test command,
create a new plan; citing an existing result does not itself require a new run.

For a justified gap, distinguish missing inputs from missing observations. When
the cause is unclear, compare the original test with input-only, assertion-only,
and combined changes within the agreed budget. Keep the requirement and selected
candidates fixed; record interactions rather than forcing one cause per survivor.

If a mock or fake intercepts the affected behavior, identify the caller/dependency
boundary first. Compare the real local dependency and its substitute against the
same observable contract when needed. Check specified results, exceptions and
state changes; allow differences the contract permits. Replaced dependency internals
need not execute in a caller unit test. An exact-call mismatch establishes a useful
failure only when the contract requires that call, not merely because it kills more
mutants. Start with ordinary contract tests before attributing value to mutation.

Use the guide's review record to separate observed execution, proposed test changes,
and human acceptance. Leave unmeasured costs and unreviewed proposals explicit.

## Respect resource stops

Resource guards are essential to unattended local use. Check the backend and the
combined allowance of concurrent process trees; memory limits do not cover the
in-process analyzer, and disk guards are cooperative without a quota. Stop and
diagnose resource-limit, measurement, or failed/deferred-cleanup results before
another run. Do not silently raise agreed limits, weaken enforcement, or repeatedly
retry a resource-exhausting command. Consult the user before accepting more resource
consumption or weaker enforcement. Report retained paths and unverified work.

## Use the same hoimin version

Keep the hoimin version used to create the plan throughout the improvement loop.
For setup on another project, follow
[PyPI setup](installation.md): install with
`uv tool install --python 3.14 hoimin`, or use the pinned `uvx` alternative.
If the version must change, regenerate the plan. To validate unreleased changes
to hoimin itself, use a build of the working tree.

The [usage guide](https://hayaosuzuki.github.io/hoimin/docs/usage/)
documents plan/verify and platform limits. This package includes its own setup
reference and does not require an installed sibling skill.

## Keep one plan valid

1. Keep `PLAN.json` and verify reports in a temporary directory outside the repository.
2. Keep the plan's root, selector, profile, operators, limits, fingerprint inputs, and test argv
   unchanged while improving tests. Test-only changes are expected: every verify still runs a
   fresh baseline with those new tests.
3. Discard and regenerate the plan before verify if production target source or a fingerprint
   input changes. Also replan before changing selector, operators, profile, limits, or test argv.

## Keep verification disk-safe

Use a plan with explicit disk limits, defaulting to `--jobs 1`,
`--max-workspace-size 8GiB`, and `--min-free-space 10GiB`. Changing them requires explicit user
approval and a new plan. Stop before `verify` if free-space measurement fails, the repository or
temporary filesystem has 10 GiB or less available, or another mutation run is using the same
root. Stop the loop after a disk-limit stop, measurement failure, or failed/deferred cleanup;
diagnose it and account for any retained path before another verify.

Keep the plan and reports in the immutable `mktemp -d` path established by the planning workflow,
with its cleanup trap active for success, failure, interruption, and cancellation.
Remove only that exact temporary directory. Never delete its parent or use a glob. Treat cleanup
failure as terminal and report the retained exact path.

Before every verify or reverify, check both filesystems:

```console
python3 -c 'import shutil, sys; limit = 10 * 1024**3; sys.exit(0 if all(shutil.disk_usage(path).free > limit for path in sys.argv[1:]) else 1)' . "$temp_dir"
```

## Improve one selected candidate

1. Before running `verify`, inspect the candidate's original expression, replacement,
   symbol, and line in `PLAN.json`. Identify the project requirement it could violate.
   If you can identify such a requirement, verify the selected ID and preserve the
   report. For candidates outside the project's contract or with unresolved scope,
   record the reason for leaving the ID unselected.

   Use the derived `status` in schema-10 JSONL
   `mutant_finished` for its verdict. A nonzero termination alone does not establish
   killed: `close_timed_out` output makes `Exit(1)` an `error`. Strict readers reject
   status/outcome disagreement with exit 2; JSON Schema alone checks only shape.
   Reused killed/survived results retain their saved provenance, and `not_run` can
   include cancellation after a process started. Diagnose those incomplete/error
   cases before continuing the improvement loop.

```console
hoimin verify "$plan_path" --candidate '<ID_FROM_PLAN_JSON>' \
  --report-out "$temp_dir/verify-001.jsonl.zst"
```

Execution writes JSONL events without a format selector. Read candidate results
from `mutant_finished` and the final counts/completeness from `run_finished`.
Use the saved Zstandard report as progress or review input. Choose trusted projects, tests and plans when executing.

2. If it survives, check the affected project requirement and its existing coverage.
   For a justified gap, add or strengthen the smallest behavioral test that observes the affected
   behavior. Avoid implementation-detail mocks, unrelated tests, or production changes made only
   to kill the mutant.
3. Run the normal test command. If it fails, repair or report that failure before verifying again.
4. Reverify the same candidate. Confirm that the test passes on the original and
   detects the mutant for the intended behavioral reason. A completed killed result
   without that reason is insufficient evidence of a useful improvement. Investigate
   a remaining survivor only within the agreed budget; a baseline failure, incomplete
   run, cancellation, or error stops the loop for diagnosis.

## Compare and stop honestly

Use `hoimin progress` only when every supplied report covers the identical candidate-ID set.
Do not use arbitrary one-candidate or changing-subset verify reports to infer
improvement, stalls, or saturation. When a planned candidate remains unverified, say so. When
`PLAN.json` was truncated, also say that candidates outside its retained partial set were never
enumerated.

Read progress output as schema 3 for both ordinary and `--details` invocations.
The required `details` field is null when not requested; a requested object can
have `available: false` for an unusable final pair.

Stop at the agreed scope or budget, or when no justified test improvement remains.
Progress saturation is an observation about comparable reports, not evidence that
all behavior is covered or all remaining mutants are equivalent.

## Final report

State the production target, test argv, plan profile and fingerprint inputs, selected candidate
IDs, each candidate's final status, tests added or strengthened, any replan reason, and unverified
or truncated-away candidates with their rationale. Keep temporary manifests and reports out of the
repository unless the user asks to retain them.
For each proposed improvement, include the requirement, existing coverage,
input/assertion or dependency-boundary diagnosis, intended failure evidence,
adopt/reject/defer recommendation, and any unmeasured review or maintenance cost.
An agent recommendation is not human acceptance.
