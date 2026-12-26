---
okf_version: "0.2"
---

# hoimin design and audit catalog

Use this index to find current maintainer procedures, design rationale and
historical evidence. Begin with the guide for your task, then follow its linked
contract and original sources. See the [scope and evidence guide](overview.md)
before interpreting a historical result as a current guarantee.

- [Budget projection and warning order](budget-projection.md) — timeout calculations, model proofs and Rust replay coverage.

- [Inheritance mutation research 1123](mutation-research-1123.md) — restricted override deletion and delegation movement, overlap and evidence limits.
- [Behavioral mutation research 1125–1131](mutation-research-1125-1131.md) — seven restricted defaults, reconsidered methods and execution evidence.

## Start with your task

The guides below own reusable procedures; concepts and dated records explain
their rationale, implementation boundaries and observed evidence:

| Task | Current guide | Contract or evidence |
| --- | --- | --- |
| Improve a project's tests | [Plan/verify loop](../../user/guides/usage.md#plan-and-verify-with-an-agent) | [Product direction](product-direction.md) and [selection contract](design/selection-plan-verify.md) |
| Change execution limits or cleanup | [Limits](../../user/guides/usage.md#limits-and-defaults) and [disk safety](../../user/guides/usage.md#disk-safe-execution) | [Runtime lifecycle](design/runtime-lifecycle.md) |
| Isolate database-backed tests | [Database and queue setup](../../user/guides/usage.md#tests-that-use-a-database-or-queue) | [Hook lifecycle](design/runtime-lifecycle.md#database-isolation-across-test-commands) and [fingerprint inputs](design/fingerprint-inputs.md#managed-environment-configuration) |
| Change saved plans, reports or sessions | [Compatibility](../../user/reference/compatibility.md) | [Selection](design/selection-plan-verify.md) and [session/report contracts](design/session-report.md) |
| Change or validate the CLI | [Generated CLI procedure](../guides/contributing.md#generated-cli-reference) and [quality gate](../guides/contributing.md#local-quality-gate) | [CLI reference scope](cli-reference.md) |
| Diagnose CI, release publication or archive expiry | [CI](../ci/index.md), [releases](../releases/index.md), [retention](../releases/index.md#release-retention-and-recovery) and [PyPI recovery](../releases/pypi-publishing.md) | [CI validation](ci-validation.md), [provenance](release-provenance.md) and [PyPI evidence](pypi-publishing.md) |
| Edit documentation or interpret an audit | [OKF update procedure](../guides/okf-workflow.md) and [site publication](../guides/documentation.md) | [Evidence guide](overview.md) and [Lean evidence limits](audits/lean-evidence.md) |

## Maintainer playbooks and scope

These links explain decisions and scope. Follow their guide links for current
commands rather than copying commands from a dated design or execution report:

- [Product direction](product-direction.md) - Local AI-agent test improvement, score limitations, resource guards, and feature priorities.

- [Agent skill distribution](../../user/guides/agent-skills.md) - Standard skills packages, GitHub CLI installation and release validation.

- [Documentation publication](documentation-publication.md) - Searchable main site, permissions, activation and reruns.

- [Catalog scope and evidence guide](overview.md) - Source revisions, evidence levels, untracked material and updates.
- [Development reference and update procedure](../guides/okf-workflow.md) - Starting work, creating concepts, updating sources/indexes and completion checks.
- [Discussion intake and activation](discussion-intake.md) - Report forms, minimal reproductions, category setup and post-merge verification.
- [AAA test structure](test-structure.md) - Readable arrangement, subject operations and assertions in Python and Rust tests.
- [Updating the Rust pin and minimum version](rust-toolchains.md) - Stable updates, nightly validation, update PRs and distribution checks.
- [Publishing wheels to PyPI](pypi-publishing.md) - Automatic publication through TestPyPI, Trusted Publisher registration, attestations and reruns.
- [Compatibility and change notices](compatibility.md) - Current CLI contracts, local execution exit codes, historical format changes and compatibility policy.

- [Archive and wheel execution checks](artifact-smoke.md) - Byte identity, Linux ABI, evidence and publication gates.

- [Release artifact SBOMs](release-sbom.md) - Cargo dependency graph scope, artifact mapping and pre-publication validation.
- [GitHub Release provenance](release-provenance.md) - Attested/published file identity, source identity, validation and publication gates.

- [Dependency licenses, sources and updates](dependency-policy.md) - Python/Rust version ranges, locked graphs, scoped license exceptions and build-script review.

- [CI selection and required checks](ci-validation.md) - Conservative diff classification, aggregation, strict workflow checks and publication permissions.
- [CLI reference generation and synchronization](cli-reference.md) - Generation from Rust definitions, handwritten guidance and synchronization checks.

# Designs and contracts

Use these topic summaries to locate rationale and source references. Check their
recorded revisions against the implementation you are changing:

- [Architecture](design/architecture.md) - C4 views, shared source access, test-support ownership, and state transitions separated from I/O.
- [Python analysis and candidates](design/analyzer.md) - Syntax, name resolution, user-defined exceptions, byte ranges and input scale.
- [Target selection, plan and verify](design/selection-plan-verify.md) - Ranking, subsets, seeded sampling and saved-format revision questions.
- [Resources and cleanup](design/runtime-lifecycle.md) - OS-specific limits, cleanup ownership and report writing.
- [Sessions and reports](design/session-report.md) - Database ownership, report validation, local execution exit policy and opt-in JSON diagnostics.
- [Historical JSON mutant spool](design/json-report-spool.md) - Retired aggregate writer contracts and their recorded evidence.

- [Fingerprint input globs](design/fingerprint-inputs.md) - Shared traversal across include globs and input-order errors.
- [Collection annotation references](design/annotation-builtins.md) - Bidirectional concrete types, deferred evaluation and scope checks.
- [Survivor review](design/survivor-review.md) - Candidate identity, review-owned input policy, JSON presentation and assessment history.
- [Release version checks and Rust contracts](typed-results-and-contracts.md) - Expected failures, optional budget checks, and evidence limits.

# Audits and verification scope

- [Software-testing research evaluations](testing-research-evaluation.md) - Seven
  techniques, controlled and real-code comparisons, adopted skill guidance and
  evidence required before adding dedicated product features.

- [Slice/division operators and survivor-directed selection evaluation](mutation-research-1121-1122-1124.md) - Issues 1121/1122/1124, default-on implementation, bounded comparisons and selection deferral limits.

Treat these as evidence at their recorded revisions, inputs and environments,
not a claim that every current host or commit passed the same checks:

- [Design and resource audit after PR 1093](audits/design-2026-10-23-post1093.md) - Fixed JSON buffer and Tokio follow-up, new type/state/performance candidates declined, session companion defect; audit included with #1094 implementation.
- [Design and resource audit after PR 1090](audits/design-2026-10-23-post1090.md) - JSON record buffer/write tradeoff, retained type/state boundaries and unresolved companion admission; audit included with #1092 implementation.
- [Design and resource audit after PR 1088](audits/design-2026-10-22-post1088.md) - Session companion hardlinks and transient descriptor copies; audit included with #1089 implementation.
- [Design and resource audit after PR 1084](audits/design-2026-10-22-post1084.md) - Reproduced session hardlink source modification, borrowed tokens and review candidates; #1085–#1087, audit included with implementation.
- [Design and resource audit after PR 1080](audits/design-2026-10-22-post1080.md) - Verify membership work, finite mutation reads and borrowed identity; #1081–#1083 and implementation follow-up.
- [Design and resource audit after PR 1076](audits/design-2026-10-22-post1076.md) - Review admission, borrowed history rendering and mutation source work; #1077–#1079 and implementation follow-up in PR #1080.
- [Design and resource audit after PR 1069](audits/design-2026-10-22-post1069.md) - Original manifest read budgets, first-store publication and rejected type/state changes; #1070–#1071 and implementation follow-up.
- [Design and resource audit after PR 1064](audits/design-2026-10-22-post1064.md) - Source scope, finite reads, Windows state and evidence navigation; #1065–#1068 and implementation follow-up.
- [Design and resource audit after PR 1059](audits/design-2026-10-22-post1059.md) - Symbol admission, artifact boundaries and rejected state/compatibility alternatives.

- [October 2026 design-audit history](audits/design-history-2026-10.md) - Eight archived reviews, completed follow-ups and conditions for reconsidering earlier decisions.

- [Additional audit Lean integration report](../work/reports/2026-09-15-followup-lean-promotion.md) - Six models, 33 theorems, 58 inputs and unresolved implementation correspondence.

- [Nullable mutation eligibility](audits/nullable-gates-2026-09.md) - #564/#565 reproductions and Lean validation of name resolution and type-argument trees.

- [Copy policy and session resume](audits/resume-copy-2026-09.md) - #563 verdict reuse and Lean/public-CLI/SQLite comparisons.

- [Declaration-only annotations and candidate precision](audits/declaration-only-2026-09.md) - Binding preservation, function-local declarations and 14 public-plan/CPython regression inputs.

- [Evaluation order and unselected method allocation](audits/evaluation-order-2026-09.md) - #560 evaluation order, #561 skipped replacement allocation and cumulative allocation checks.

- [Deferred annotations and collections.abc.Set audit](audits/annotation-followup-2026-09.md) - #558/#559 reproductions, cache retention proofs and type-name comparisons.

- [with suppression and finally analysis cost](audits/with-finally-2026-09.md) - Suppression fixes and #557 duplicate-traversal reduction/visit-count gates.

- [Implicit exceptions and finally](audits/implicit-finally.md) - Typing-derived merges, small Lean models and public-plan correspondence.

- [Reading Lean audit evidence](audits/lean-evidence.md) - Model proofs, finite search, Rust comparisons and hosted checks.
- [2026-09-11 boundary audit](audits/boundary-2026-09.md) - Cross-cutting analysis, selection, execution and persistence results and unverified conditions.
- [Progress-input follow-up](audits/progress-input.md) - Historical 368/564 observations, JSONL reading and verification scope.
- [July 2026 Rust audit](audits/rust-2026-07.md) - Initial finding classification and host constraints.

- [Performance validation by input shape](audits/performance-shapes.md) - Execution gates, release measurements, dependent PRs and evidence limits.
- [Measuring test execution costs](test-execution-costs.md) - Collection/build/runtime separation, measured fixture costs and retained integration coverage.

- [Cross-boundary contract fixtures](audits/boundary-contracts.md) - Strict execution, complete reporting and unverified conditions.

- [September 2026 analysis audits and regression integration](audits/analysis-2026-09.md) - Original evidence, fix PRs and formal tests for #545 through #549.

## Research and adoption decisions

Read the conclusion and limitations before reviving a deferred feature:

- [Mutation-based fault localization](../work/mutation-based-fault-localization/README.md) - Historical Python failures, coverage comparison, bounded mutation evidence, and remaining adoption questions for #1188.
- [Runtime performance and maintenance](../work/performance/2026-10-12-runtime-improvements.md) - Measured decisions for #813–#815 and artifact-reader/release-policy ownership for #816–#817.
- [Second-order mutation adoption](second-order-mutation.md) - Bounded research, first-order comparison and the decision to defer composite infrastructure.
- [Constrained mutation search and differential test generation](mutation-search.md) - Measurements on fixed functions, adopted scope, guided search and CrossHair limits.
- [Fuzzing maintenance adoption](fuzzing-adoption.md) - Corpus replay evidence, property reuse and bounded exploration decisions.

# Finding original sources

Use the source catalogs to find original decisions and execution records. Their
titles and metadata retain the original language and historical scope:

- [Source catalog entry point](references/index.md) - Design, audit and report lists.
- [Design catalog](references/design-documents.md) - Index of all original design Markdown.
- [Audit and report catalog](references/audit-documents.md) - Index of all original audit and report Markdown.
