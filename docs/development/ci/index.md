# CI selection and workflow checks

This page describes CI for developing and releasing hoimin itself. The product's
primary use is [local, resource-bounded test improvement by an AI agent](../../user/about/product-principles.md).
Running hoimin against a user's project in CI is outside the intended product
scope. Product commands provide no mutation-score or regression gate. The checks
below validate hoimin itself.

Linux CI runs on pull requests and merge groups. Manual runs select all checks.
The weekly run on Sundays at 03:47 UTC selects the full formal suite, plus the
usual quality, workflow and aggregation checks. It skips the Rust test matrices
and wheel builds.
For pull requests the planner compares the merge base with the PR head. For
merge groups and the release workflow's main push it compares the event's
base and head. It includes deleted paths and both sides of renames. An unknown
path or an unavailable diff selects all checks.
Workflows set `UV_MANAGED_PYTHON=1` and use `astral-sh/setup-uv` to activate
the selected Python environment for scripts and subprocesses. Change selection,
result aggregation and quality tooling use Python 3.14.
The Linux and manual Windows/macOS Rust test jobs run on Python 3.14 and 3.15.
Wheel smoke checks exercise the same built wheel on both versions in Linux CI, manual Windows/macOS CI and all three platform release jobs.
macOS release builds use `macos-26`; packaged archive smoke checks and the manual
non-Linux matrices use `macos-15` to exercise the distribution on an older
supported runner. SBOM build-environment metadata identifies the build runner.

The dependency audit workflow checks licenses and sources in both Rust workspaces in addition to vulnerability scanning.
See the [dependency policy](../dependencies/policy.md) for its scope and build-script diff reviews.

## Selecting checks

The [planner](../../../tools/ci_selection.py) combines requirements across all
changed paths. Quality and workflow checks always run. The Linux wheel job also
runs the full Python test suite. The three-platform preview runs separately in
`release.yml` for packaging inputs and on manual dispatch without a tag.

| Change | Additional checks |
| --- | --- |
| Documentation Markdown, except the generated CLI reference and schemas | Dedicated documentation build for the documentation site |
| `docs/user/reference/cli.md` | Rust suite and CLI reference synchronization |
| Ordinary Rust source or fixtures | Rust suite, boundary contracts, Python tests and Linux wheel |
| Core code, CLI progress and report inputs, worker and disk support | Quint Connect for live correspondence where applicable |
| Core code, CLI session, shell, workspace or replay tests | Rust trace replay |
| Quint models, TLC configuration, committed histories or model driver | Four Quint/TLC shards |
| Quint histories | Also Rust validation, replay, Lean checks and boundary contracts |
| Quint Connect workspace, vendored ITF or Connect driver | Quint Connect |
| Lean definitions, generators or corpora | Lean audit, Rust suite and boundary contracts |
| Python tests | Python suite and Linux wheel |
| Build manifests, lockfiles for shipping packages, toolchain, release tooling, schemas or package metadata | Three-platform preview and Linux wheel |
| CI workflow | All Linux CI jobs |
| Planner itself, unclassified path or missing diff | All checks including the preview |

Quint models imported by Connect also trigger Connect. The Lean audit consumes
the report graphs, generated release models and committed histories. Changes to
those inputs run that audit. The shared resource guard and toolchain inputs
select their consumers. When adding a model import or a new adapter, update
the planner and the path-selection tests together.

The aggregate `CI result` requires a valid plan and a successful result for each
selected job. A missing, failed or cancelled job fails aggregation. Only
unselected jobs may be skipped. A newer PR run cancels superseded PR checks
and previews.

## Configuring required checks

The [main ruleset](https://github.com/HayaoSuzuki/hoimin/rules/24639058)
requires the GitHub Actions `CI result` check and an up-to-date branch
(confirmed 2026-12-27). Update the PR branch when `main` advances. Keep these
requirements in place because the release workflow relies on pre-merge CI.
The former organization's Pulumi configuration does not control this rule.

A push to `main` starts the [release workflow](../releases/index.md#github-releases)
without repeating PR CI. Tag reservation requires a successful change plan and
an exact match between the push SHA and a merged PR in this repository. Rust
changes also require the delegated cgroup test when explicitly enabled. Only
a successful reservation can initiate a publication build. A push cannot
fall back to a preview when a gate fails.

## Running workflow checks locally

```console
uv sync --frozen --group workflow --no-install-project
uv run --frozen --no-sync python -m tools.workflow_lint
uv run --frozen --no-sync pytest tests/test_workflow_lint.py tests/test_ci_selection.py tests/test_ci_selection_workflow.py tests/test_ci_metrics.py
```

The checker enumerates every `.yml` and `.yaml` file directly under `.github/workflows/`.
The workflow dependency group permits minor and patch updates of actionlint,
ShellCheck, and zizmor within their current major versions, including the
ShellCheck 0.x series. Exact versions are recorded in `uv.lock` and updated
together by Renovate.
zizmor runs offline in auditor mode at every severity, including informational findings; ShellCheck rules are not excluded wholesale.
These checks need no secrets, write permissions, or SARIF uploads, and fork PRs run the same checks.

actionlint 1.7.12 writes stdin before starting its child process, which can hang on Windows when a long script exceeds the pipe capacity.
Its internal ShellCheck invocation is disabled; the same wrapper CLI runs ShellCheck separately for each bash/sh step.
All operating systems use this path to avoid platform differences.
actionlint and zizmor check Actions expression syntax and trust boundaries; expressions are replaced with placeholders before scripts are passed to ShellCheck.

The SBOM tools' PATH is set only in the steps that use them, removing the need to write to `GITHUB_PATH` or suppress a finding for that write.
On Windows, Git Bash uses `cygpath` to convert the runner's native paths.

Suppressions are limited to an inline `zizmor: ignore[...]` on the relevant line with a comment explaining the reason.

| Rule | Location and reason |
| --- | --- |
| `artipacked` | Tag reservation; pushing the tag requires credentials |
| `self-hosted-runner` | Live delegated-cgroup validation; main pushes with explicit opt-in only |

zizmor warns that it does not support evaluating `GITHUB_ENV` writes inside Python shell steps.
This tool limitation is not counted as successful detection.
Isolated fixtures check that the actual tools reject invalid expressions, ShellCheck violations, template injection, and excessive permissions.

## Measuring execution time

```console
uv run --frozen --no-sync python -m tools.ci_metrics --run RUN_ID --output docs/development/performance/ci/after-ci.json
```

The tool uses authenticated `gh` to fetch the run and all jobs from its latest attempt.
It records elapsed seconds, the number of executed jobs, total job time, and the wait from `created_at` to `started_at`.
Delays from the start of the run, including waits for dependencies, are recorded separately from queue time.
Missing timestamps are not replaced with zero, and skipped jobs are not counted as executed.

Before CI selection was introduced, CI run `38023706140` took 694 seconds, executed 10 jobs, and totaled 2803 job-seconds and 28 queue-seconds.
The corresponding preview run `38023706209` took 624 seconds, executed 5 jobs, and totaled 1387 job-seconds and 19 queue-seconds.
The retrieved data is stored in the [measurement records](../performance/ci/).
This is one SBOM implementation change, not an average for documentation changes or a measured reduction rate.
After CI selection was introduced, a comparable full-validation PR had CI run `38031404421` at 723 seconds, 13 jobs, 3080 job-seconds, and 37 queue-seconds; preview run `38031404452` took 690 seconds, 6 jobs, 1470 job-seconds, and 20 queue-seconds.
Both PRs changed workflows and distribution inputs, selecting all checks.
The job count increased with the new lightweight jobs. A comparison of single runs with different changes and cache states does not establish that CI selection caused a speedup or slowdown.
Documentation-only, Rust-only, and formal-only changes need separate measurements under the same conditions. The documentation-only reduction rate has not been measured.
Post-change hosted-runner measurements must not be inferred from local validation.

The design and five self-reviews at each stage are documented in the [verification record](../work/reviews/2026-10-10-ci-selection.md).

## Rust test runner evaluation

On 2026-10-11, cargo-nextest 0.9.148 was evaluated in the existing Linux Rust job with two concurrent workers.
The test lists matched, but neither workspace execution nor repeated timeout tests showed an improvement in execution time, so the existing cargo test runner was retained.
See the [evaluation results](../performance/nextest/2026-10-11-linux.md) for measurement conditions, resource usage, ignored tests versus runtime skips, and reproduction steps.
Nightly shuffle, contracts, and OS-specific validation also remain in place.


## Budget projection checks

Changes to `hoimin-core` select Rust, Quint Connect and trace replay. The Lean audit
checks the projection fixtures, replays the Quint histories and compares the
reachable states and transitions with the model. Rust tests replay the same
inputs against the production functions and the run machine. See
[budget projection](../knowledge/budget-projection.md) for the scope of each check.

## Non-Linux test concurrency

The manual non-Linux Rust job runs the complete Windows workspace test suite
with `--test-threads=2`. This bounds test-harness contention while Python-based
Job Object fixtures establish readiness; their shared six-second runtime and
cleanup assertions remain unchanged. The macOS workspace suite uses its existing
default harness concurrency. This controlled test setup does not establish
production timing under arbitrary host load. The
[Issue #999 record](../work/reports/2026-10-19-issue-999-creusot-adoption.md)
retains the failed full-suite run and the prior issue #967 scheduling evidence.
