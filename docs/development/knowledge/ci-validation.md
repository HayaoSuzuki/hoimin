---
type: Contract
title: CI selection and required checks
description: Conservative diff classification, result aggregation and workflow validation.
status: draft
catalog_revision: 00893465e0328204453e5008dc3884035b85c7bd
sources:
- id: maintenance
  resource: ../../../.github/workflows/release-maintenance.yml
  revision: 9bfea73629ddfd96c81ff315f59751715bfcdd28
  working_tree: clean
  sha256: cba034ddc5c9e7ad505df018989e8ac94dfca0076a2084bfb530c3c00ad334ad
- id: guide
  resource: ../ci/index.md
  revision: 22c0b43c6bff650321e49a6b6d3a808137def4dc
  working_tree: modified
  sha256: 95be41486d830b920f018712380704111892b56ec29c10f9bdac566cacee6e26
- id: planner
  resource: ../../../tools/ci_selection.py
  revision: c08fef10e847f1ee2d0354776d1706f36e3af85c
  working_tree: modified
  sha256: a2b7371601d078fd19b543f6acb5b3514f54392643fcc6784524518082cd4ff5
- id: ci
  resource: ../../../.github/workflows/ci.yml
  revision: 9bfea73629ddfd96c81ff315f59751715bfcdd28
  working_tree: clean
  sha256: c2814e167471912f8fd8a9a2955b6e7ed5d02519408e07b1270c71df832a6ee0
- id: recovery
  resource: ../../../formal/quint/README.md
  revision: c516602cff4c837865c254b76b5dea4e146ed11f
  working_tree: clean
  sha256: b695a544493e1b1250fec17693863c677474931a002c881b25c3f6872ab74995
- id: release
  resource: ../../../.github/workflows/release.yml
  revision: 9bfea73629ddfd96c81ff315f59751715bfcdd28
  working_tree: clean
  sha256: c423e9c7ef1b0ec7dbfe813081b828610b2e574b8ef2edbc10abd21fd0b4eabb
- id: non-linux-ci
  resource: ../../../.github/workflows/non-linux-ci.yml
  revision: 9bfea73629ddfd96c81ff315f59751715bfcdd28
  working_tree: clean
  sha256: 6193169de75614a603c3694c6c934c9b1c216ec2c61587904bab6228b98b1f43
- id: creusot-image
  resource: ../../../formal/creusot/Dockerfile
  revision: 22c0b43c6bff650321e49a6b6d3a808137def4dc
  working_tree: modified
  sha256: 0bbba658f3427ebe21df8238e03ee0644097215913be0e4e05efa339498a6eea
---

# Selection and aggregation contracts

Unknown diffs select all checks.
Documentation changes still run change selection, quality/workflow checks, and aggregation.
Aggregation requires success for required jobs and rejects failure, cancellation, skipping, or missing results.
Only intentional skips of unselected conditional jobs are accepted.[^planner][^ci]

Changes to generated `docs/user/reference/cli.md` select Rust validation even when documentation is the only change.
The Rust job runs the generator with `--check` to reject differences between CLI definitions and generated documentation.
See [CLI reference generation and synchronization](cli-reference.md) for scope and regeneration.[^planner][^ci]

Changes to the Quint verification drivers select Python, Rust, formal, and
distribution checks.
Changes to production budget arithmetic and Creusot specifications continue to
select the Creusot proof job, including when a change also touches a Quint
driver.[^planner][^ci]

# Analysis diagnostics

The Lean audit checks the warning queue, its correspondence with the
completion ledger, the committed Quint histories and the generated
analysis graphs. The scan proof covers an arbitrary positive number of
targets. Nine deliberately corrupted histories exercise warning delivery
and spool handoff. The Rust tests vary selection modes and baseline
acknowledgement timing. They also replay two-target histories with and
without repeated warnings. These tests cover finite schedules on one worker.[^ci][^recovery]

# Candidate selection

The Lean audit replays the explicit stream, ordered discovery and ordered
drain schedules. It checks the generated graphs for drift and rejects
eleven altered histories. The Rust replay compares public dispatch and
report effects across the generated graphs. Stops cover discovery,
indexed reads and outstanding apply requests up to the first successful
apply callback. The ordered tests reserve enough workers for every
selected candidate.[^ci][^recovery]

# Active workers

The Lean audit checks per-worker accounting and a bound on successful
replies after an active stop. The proof allows any worker count and
assumes one loaded candidate per worker, no new interruptions and no
failed replies. CI replays both session settings from Quint, tests eight
altered histories and checks the generated graphs for drift. The Rust
test compares each graph edge with the public machine and measures
shutdown replies for all three stop causes at each active state. This
replay covers two workers and three process outcomes.[^ci][^recovery]

The [stream audit](../../../formal/quint/README.md#worker-reuse-and-unread-candidates)
checks candidate ownership, serialized reads, journal preservation and
shutdown through unread candidates. The Lean proof allows arbitrary
worker and candidate counts. It covers cap precedence and the preservation
of accepted cache hits. The Rust replay uses 21 configurations with ordinary
selection, all stored statuses and fixed process outcomes by position. It
checks public effects and the predicted number of replies from every
active stop to completion.[^ci][^recovery]

The [resumed candidate audit](../../../formal/quint/README.md#resumed-candidate-lookup)
checks when a reused result counts and how many successful replies remain
after cancellation or an output failure. CI compares 12 Quint histories
with Lean, rejects nine altered snapshots and checks the generated corpus
for drift. Rust replays every enabled state/input pair of this single-worker
model, including late replies after finalization. For cancellation of the
first candidate, Lean connects this model to the uncapped single-worker
stream with any number of unread candidates. Rust checks the handoff
with zero and two unread candidates.[^ci][^recovery]

The [parallel failure audit](../../../formal/quint/README.md#parallel-failure-recovery)
checks ten Quint histories and rejects eight altered snapshots. Lean proves
a tight bound on successful replies after one generic failure and relates
resumed output recovery to that same model. Rust replays 36,032 failures
across the active stream states. It checks sibling retirement, duplicate
replies, output order, counts and termination. Delivery failures stop after
the diagnostic and cleanup. These checks assume that recovery requests
succeed.[^ci][^recovery]

The [recovery failure audit](../../../formal/quint/README.md#failures-during-recovery)
allows further failures. Lean proves a tight reply bound that grows by one
per candidate output retry. It also proves that stops from cleanup onwards
preserve the recovery steps and the first confirmed disk observation.
Rust replays 1,462 distinct recovery sequences with additional failures
and checks two late stop schedules per reachable final stage and plan.
CI checks the generated control graphs with the stream corpus.
The [interrupt audit](../../../formal/quint/README.md#interruptions-before-cleanup)
covers earlier stops, retirement and the first disk diagnostic. It checks
a tight bound with repeated stops and a separate bound under assumptions
on scheduler events and output errors. The Rust replay compares 1,086,104
public machine transitions and 1,070 worst-case histories.[^ci][^recovery]

The [serial recovery audit](../../../formal/quint/README.md#stops-queued-during-serial-recovery)
covers the stop queued behind a failed commit or write. Lean proves the
reply bounds with this stop and models the shutdown cutoff. CI checks
the generated histories and seven altered decisions. The CLI test compares
43 serial histories and four output spool failures on one worker. Twelve
waits expire before recovery starts.[^ci][^recovery]

The [admission audit](../../../formal/quint/README.md#recovery-after-disk-admission-refusal)
checks both disk refusal codes across 1,328 ordinary recovery paths and
preserves the first error when the monitor later observes a limit. The
[finalization check](../../../formal/quint/README.md#report-acknowledgement-after-cleanup)
distinguishes a written report from its acknowledgement. It compares 212
CLI transitions and submits the two withheld replies after deferred
cleanup to a separate copy of the public machine. SQLite readback checks
which runs finished.[^ci][^recovery]

The [final JSONL comparison](../../../formal/quint/README.md#final-jsonl-write-after-a-rejected-save)
checks 388 histories after SQLite rejects a candidate save. A failed
record flush can leave a complete line visible without an acknowledgement.
Lean proves coverage of the modeled combinations and preserves the order
of errors when mapped to the earlier delivery stages. CI checks eight
altered predictions. The CLI tests compare 2,020 submitted transitions
and verify that resume executes the missing candidate again.[^ci][^recovery]

The [final delivery wait](../../../formal/quint/README.md#waiting-for-the-final-jsonl-record)
comparison covers 140 histories. In 60 the CLI returns while a blocking
operation still holds the delivery child. The test records the bytes
and the child lifetime at three points, verifies the SQLite results
and resumes each session. Lean proves when the final frame can change
after return. CI checks eight altered predictions.[^ci][^recovery]

The [named archive comparison](../../../formal/quint/README.md#named-archives-and-session-completion)
checks publication, session closure and resume in 264 CLI histories.
The [receipt comparison](../../../formal/quint/README.md#archive-receipts-after-session-close)
adds 96 histories, including 32 for an unsupported exclusive rename on
Linux and macOS. It checks the worker result, the waiter's response and
the shell result after resource close. Lean proves that a stopped gate
cannot grant a new hard link attempt after the rename fails. CI checks
20 altered predictions across both corpora. The combined model
accounts for 32 cases where the shell result differs from the
standalone export result.[^ci][^recovery]

The [report graph comparison](../../../formal/quint/README.md#report-graphs-and-cli-observations)
checks all 5,764 states and 9,671 distinct edges in the three finite
publication, staging and export models. The Lean audit compares fresh
TLC dumps, including repeated edges, and rejects a target swap in
each graph. It also replays all 170 transitions of 24 committed Quint
histories from their initial states. The kernel checks the receipt
projection on the 96 modeled schedules. Rust tests separately exercise
those schedules with controlled timing and filesystem errors.[^ci][^recovery]

The [archive cleanup comparison](../../../formal/quint/README.md#archive-cleanup-after-installation)
adds 352 histories on Linux and macOS. Of these, 160 pause an unlink
and 192 pause directory removal after a rename or hard link attempt.
The Rust tests compare inode identity, link count, the charge for
compressed bytes, the first cleanup error, directory contents, diagnostics,
session state and resume. Lean checks the joint projection at pause,
return and settlement. It proves which combinations of surviving names
are compatible with the caller's diagnostic codes and why a failed
directory removal cannot be retried by the same stage. CI checks eleven
altered predictions and replays three fixed cutoff histories against
the projected worker and waiter states.[^ci][^recovery]

# Process output and execution cleanup

The [process output audit](../../../formal/quint/README.md#process-output-and-shutdown-evidence)
checks the selected error and the collector's completion separately.
CI compares 27 generated task combinations with the committed table.
Each row supplies eight sets of cleanup predictions. Rust checks the
216 combinations against execution finalization, including refusal
after an earlier collector missed its deadline. Lean connects evidence
from any list of completed drains to the final disk sample and checks
admission against the disk lifecycle. It also rules out destructive
cleanup outcomes in every accepted continuation after a missed
collector deadline.[^ci][^recovery]

The [published spool failure audit](../../../formal/quint/README.md#published-spool-failures-and-cleanup)
adds 162 first-write histories and a table of 441 diagnostic pairs.
CI checks both generated files. Rust reads the first failure at the
cancellation wake, checks both pending charges and compares the
possible cleanup decisions for each pair. Lean proves the decision
sets for arbitrary finite sequences under the same failure model.
A null prediction requires witnesses for both decisions.[^ci][^recovery]

The [partial write audit](../../../formal/quint/README.md#partial-writes-to-process-output)
checks the physical ring, the descriptor offset, the logical
cursor and the outstanding disk charge. CI regenerates predictions
for 88 inputs. Rust compares 652 executions with those predictions,
including dropped waiters on both sides of charge release. Lean proves
the prefix bound and the successful ring contents for arbitrary chunk
sequences. The replay
forces a stable prefix before interruption and assumes the accounting
worker can complete.[^ci][^recovery]

The [reversal audit](../../../formal/quint/README.md#reversal-loop-and-interruption)
checks 86 transfer histories against Lean. Rust runs the reversal loop
5,074 times under controlled I/O and checks the Tokio file length guard
in 258 calls. Lean proves that the complete loop restores logical order
and that interruption preserves the file length. A scaled example
shows how the earlier count-only decision could skip rotation when
both capacity and the observed count reached the maximum.[^ci][^recovery]

The [output counter audit](../../../formal/quint/README.md#output-counts-at-the-64-bit-limit)
checks a separate truncation flag against exact stream lengths. Lean
proves the result for any finite stream of representable chunks and
connects the 64-bit cursor to the physical ring. It also proves that
large increments can be split into reads of at most 8 KiB. CI compares
72 histories against the word model and the committed table. Rust checks
432 states through the collector's arithmetic and finalization call,
plus the diagnostic label inferred from the stored counts. The test
uses a recording sink without creating large files.[^ci][^recovery]

The [baseline output audit](../../../formal/quint/README.md#baseline-output-decoding)
checks 548 read schedules. Lean proves that the 64-bit loop preserves
byte offsets and that every UTF-8 encoded string survives arbitrary
read splits. Rust checks every Unicode scalar, replays the diagnostic
events and injects read and write errors.[^ci][^recovery]

The [UTF-8 validation audit](../../../formal/quint/README.md#utf-8-validation-and-error-recovery)
proves the retry loop agrees with the byte decoder on arbitrary input in
Lean. CI regenerates the 11 distinct transition rows. Rust expands them
to 4,518,912 decisions and checks the valid prefix and error length with
and without a fixed prefix. The checks exhaust next-byte decisions for
one scalar. Arbitrary Rust executions and delivery failures remain
outside the proof.[^ci][^recovery]

The [baseline delivery audit](../../../formal/quint/README.md#baseline-delivery-and-cancellation)
proves that a cancelled stream accepts no more reads or acknowledgements.
One additional complete line can reach the writer. CI checks 728 schedules
against the generated table. Rust compares read counts, JSONL messages and
recovery at each selected interruption point. The model covers finite
action sequences inside the reader, excluding later shell warnings and
operating system read-ahead.[^ci][^recovery]

The [baseline shell audit](../../../formal/quint/README.md#baseline-warnings-and-shell-shutdown)
checks 198 output effects and 126 full shell runs against Lean predictions.
The effect tests compare read warnings, output failures, late writes and
acknowledgements. The shell tests match the baseline request ID to the
accepted transition and check its order relative to cancellation, the run
deadline or a disk reserve stop. They sample the clock exactly at the
cutoff and one nanosecond later, after a successful writer reply. The
runs use one failing child and no session or archive.[^ci][^recovery]

The [cancellation gate audit](../../../formal/quint/README.md#cancellation-requests-and-process-admission)
checks 64 interleavings of two cancellation callers and a single task.
The CLI tests replay 434 transitions for each of the baseline and mutant
dispatch paths. They observe the recorded time, lock and notification,
then check admission, process completion and the shutdown budget. These
internal fixtures keep the run deadline open during spawn. The shell
audit separately covers a second caller publishing after the deadline
while the first caller remains paused.[^ci][^recovery]

The [multi-task cancellation audit](../../../formal/quint/README.md#cancellation-with-multiple-queued-tasks)
checks 902 histories with two tasks and all 16 splits of four queued
tasks around publication. Rust replays each split with immediate and
delayed output joins. It compares outstanding IDs and task counts at
9,045 checkpoints and checks shutdown evidence while work remains and
after the final joins. The Lean proofs cover arbitrary finite gate
histories with distinct effect IDs. The replay controls setup and output
joins and uses successful commands.[^ci][^recovery]

The [timed admission audit](../../../formal/quint/README.md#two-workers-sharing-a-deadline-and-cancellation-signals)
checks two queued tasks sharing a deadline, an external flag and a
process cancellation token. Lean proves that the 704 schedules cover
the admission phases for arbitrary time gaps in this model. The CLI
tests replay 7,004 steps using nanosecond intervals and tied observations
at the origin and cutoff. A missing executable distinguishes attempts
from entry and spawn refusals. The model treats each check as atomic
and assumes setup succeeds for requests that pass entry.[^ci][^recovery]

The [admission read audit](../../../formal/quint/README.md#inside-process-admission-checks)
separates token and clock reads for one request. Lean characterizes
when the entry outcome has no equivalent single observation and proves
that both spawn locks preserve the final cancellation decision. Rust
checks 1,142 observations across 392 inputs, including contention in 61
inputs. In 12 cases the clock reaches the deadline between admission
and a call to spawn a missing executable. The audit covers the decision
to attempt a spawn and makes no guarantee about OS start time.[^ci][^recovery]

The [shared admission audit](../../../formal/quint/README.md#process-admission-reads-across-workers)
checks 974 states and 2,327 transitions for two workers. Lean proves
the clock reduction in both directions and the correctness of traversal
for tables that pass the certificate. The generator rejects a missing
edge and a wrong destination. Rust exercises all edges on 564 paths,
including cases where a worker wins the next lock ahead of a pending
caller. The general model permits at most one already authorized spawn
after expiry and none after publication.[^ci][^recovery]

The [child lifecycle audit](../../../formal/quint/README.md#from-admission-to-child-cleanup)
connects a permitted spawn to supervision, wait selection and drain
evidence. Lean proves the order of milestones for every settled trace.
Rust checks 16 combinations of ready futures and 80 real child schedules
on the portable backend, including 40 detached waiters. These schedules
assume successful attachment and cleanup. The model accepts independent
process and output evidence and checks both at settlement.[^ci][^recovery]

The [shared drain audit](../../../formal/quint/README.md#shared-drain-counters-and-shutdown-observations)
checks guard accounting across clones of one handler. Lean relates
counter updates to per-request histories for any finite worker count
and proves the ordered poll rule once dispatch stops. Rust visits
676 ordered pairs and 2,028 transitions, checks earlier failure flags
after successful children and reproduces a stale report when dispatch
resumes between loads. The model assumes ordered observations and no
counter overflow.[^ci][^recovery]

The [dispatch registration audit](../../../formal/quint/README.md#shell-dispatch-and-registration)
connects shell insertions to handler activity before the first poll.
Lean accounts for each registration and proves the drain observation
after publication or scheduler stop without a held grant. Rust checks
2,648 observations across 154 schedules with and without external
publication. The replay distinguishes an abort request from actual
wrapper destruction. It also checks that a detached waiter leaves
already transferred work active.[^ci][^recovery]

The [shell drain audit](../../../formal/quint/README.md#shell-dispatch-during-drain)
derives the scheduler stop condition from drain entry and the disk
admission rule. Either process result keeps dispatch closed after
the loop resumes. Rust compares 120 combinations of prior and fresh
evidence and checks dispatch counts through loop exit for healthy,
late reserve and timeout cases. The proof assumes one scheduler and
no other source of submissions to the handler.[^ci][^recovery]

The [effect routing audit](../../../formal/quint/README.md#effect-routing-and-registration-order)
compares the guard and classifier in the Rust source with
the Lean rendering of all 18 effect variants. Lean proves that worker
submissions preserve the order of eligible IDs and that registrations
plus a held grant fit within the disk dispatch count. Unit tests compare
submissions with registrations from every handler clone at drain and
finalization boundaries. This check detects even an extra registration
that has already been dropped.[^ci][^recovery]

The [effect queue audit](../../../formal/quint/README.md#pending-effects-and-retries)
connects completion ledger membership with FIFO dispatch. It checks
162 stop and cleanup histories through the core transition function
and the shell's pending filter. During scheduler unit tests a separate
queue tracks allocation, accepted completions and stop outcomes.
It checks the pending set and queue order at transition boundaries.[^ci][^recovery]

The [shutdown budget audit](../../../formal/quint/README.md#shutdown-budgets-near-the-clock-limit)
checks 186 inputs at ordinary and near-limit instants. With four initial
budget states, Rust compares 1,488 results with the Lean rules for
checked addition, cleanup precedence and retention of the first budget.
The platform limit is measured in whole seconds from the test origin.
The harness calls the budget helpers directly.[^ci][^recovery]

# Release assembly recovery

The Lean audit replays committed Quint recovery traces and checks the
generated state graph and legacy checksum cases for drift. Quint tests
compare every reachable successor set in the two-writer model and the
outcome of each modeled legacy cleanup attempt against Lean.[^ci][^recovery]

The progress bounds count state changes. They give no deadline for a
stalled process. Separate filesystem tests compare Python behavior against
generated cases, including process exits between removals. Those tests
cover the selected schedules only.[^recovery]

[^recovery]: [Release artifact handoff](../../../formal/quint/README.md#release-artifact-handoff), [completion ledger](../../../formal/quint/README.md#completion-ledger), [baseline restoration](../../../formal/quint/README.md#baseline-restoration), [ordered verification budget](../../../formal/quint/README.md#ordered-verification-budget), [analysis diagnostics](../../../formal/quint/README.md#analysis-diagnostics), [analysis spool handoff](../../../formal/quint/README.md#analysis-spool-handoff), [candidate dispatch](../../../formal/quint/README.md#candidate-dispatch-proofs-and-rust-replay) and [active workers](../../../formal/quint/README.md#active-workers-and-quint-connect).

# Publication and checking operations

Trusted `main` pushes clear only caches whose exact PR merge ref resolves to a
closed, merged PR. A daily pass also picks up late cache writes and redundant
archives. Manual dispatch lists eligible IDs without deleting them. The job
checks out the trusted revision and requests Actions write access, repository
read access and PR read access.[^maintenance]

Only superseded PR validation and preview runs are cancelled.
Preview is selected for distribution-input changes and manual runs.
On a `main` push, the release workflow runs CI from the same commit using read
permissions. Successful CI precedes a read-only merged PR lookup in the
canonical repository. Tag reservation has its own write permission.
Publication is gated by release asset validation and attestation.[^ci][^release]
Provenance jobs with write permissions are also limited to post-merge execution, and publication requires successful attestation and verification.
See [release provenance](release-provenance.md) for scope and hosted validation.
Jobs with write permissions do not execute PR head code.[^release]

Attestation requires successful independent archive execution, Linux-wheel execution on glibc 2.17, and ABI recording.
See [artifact execution checks](artifact-smoke.md) for details and limitations.[^release]

After successful GitHub Release publication, an optional enablement variable starts a separate `workflow_dispatch` run for PyPI publication. Production publication requires successful TestPyPI retrieval and verification. Leave the variable unset before registration; see [PyPI wheel publication](pypi-publishing.md).[^release]

All workflows are checked with actionlint, ShellCheck, and zizmor at the exact
versions recorded in `uv.lock`. Their manifest ranges permit minor and patch
updates; see [dependency update constraints](dependency-policy.md#development-update-constraints).
Do not apply severity cutoffs or blanket ShellCheck exclusions; document necessary exceptions inline with reasons.
The operational guide is canonical for local commands, exceptions, measurements, and tool limitations.[^guide]

# Unverified conditions and rechecking

The initial Linux cargo-nextest evaluation confirmed matching test lists and successful execution, but found no speedup with two workers, so cargo test was retained.
See the [evaluation results](../performance/nextest/2026-10-11-linux.md) for runtime capability skips versus ignored tests, measurement conditions, resource usage, and reevaluation scope.[^guide]

Hosted checks confirmed full-validation CI and three-platform preview success/timing, and cancellation of old CI on PR repush.
Those measurements cover PRs changing workflows and distribution inputs; documentation-only reduction rates and merge queue execution remain unverified.[^guide]
Required checks at the transferred repository were not configured at the recorded inspection; use `CI result` when enabling them.
The former organization's configuration is outside scope.
Recheck this contract and negative tests when changing path classification, job names, publication events, runners, or lint versions.[^guide]

[^guide]: [CI operational guide](../ci/index.md).
[^planner]: [Change selection and aggregation](../../../tools/ci_selection.py).
[^ci]: [CI workflow](../../../.github/workflows/ci.yml).
[^maintenance]: The workflow in `.github/workflows/release-maintenance.yml` applies the [retention policy](../releases/index.md#release-retention-and-recovery).
[^release]: [Release workflow](../../../.github/workflows/release.yml).


# Production arithmetic proof gate

`CI result` requires success from the selected `creusot` job. It checks effective
pinned tools and configuration, regenerates current-source obligations and proves
all three release targets using no-cache strategy replay. Its 30-minute budget
includes image setup; tool-image caching cannot substitute for a new proof.
Missing or stale source contracts/goals and final unproved goals fail the job.
The Lean audit separately checks the projection contract text against
the Creusot manifest. It checks the completion corpus and Quint histories,
including retirement and allocation exhaustion across the two suites.
It replays restoration and ordered verification
budget traces, rejects missing state and input pairs, and checks the
generated graph for pending baseline output against the Lean model. See
the [proof contract and evidence](creusot-budget-proofs.md) for the
scope of the arithmetic and warning order theorems.[^ci][^recovery]

# Python runtime coverage

Project scripts use uv-managed Python 3.14 or 3.15. Workflows activate the
selected environment before running Python. The Linux wheel build and ABI
check mount the runner's Python installation read-only. The Creusot image
installs Python 3.14 with uv during its build.[^ci][^release][^creusot-image]

Linux Rust validation and manual Windows/macOS Rust validation run with Python 3.14 and 3.15. Each Rust matrix job sets `UV_PYTHON` to its selected version so the syntax compiler oracle uses the intended interpreter.[^non-linux-ci]
Performance artifact names include the Python version so matrix jobs cannot overwrite one another.
Change selection, aggregation and quality tooling retain Python 3.14 as their common baseline.[^guide][^ci]

Development and release wheel jobs exercise the same wheel on both versions.
Both release smoke steps must succeed before the platform artifacts can reach validation and publication.
These workflow conditions describe required checks; successful local Windows execution does not establish successful hosted Linux/macOS execution.[^guide][^release]

[^non-linux-ci]: [Manual non-Linux Rust matrix](../../../.github/workflows/non-linux-ci.yml).

[^creusot-image]: [Creusot build image](../../../formal/creusot/Dockerfile).
