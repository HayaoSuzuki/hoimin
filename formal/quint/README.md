# Quint / TLC state-machine verification

This follows the finite model and negative control in `pytest-allpair/formal/quint`.
Quint describes TLA state machines; TLC enumerates their reachable finite states.
Apalache 0.62.4 translates Quint to TLA+, while TLC performs the check. These
checks complement the Lean proofs and Rust replay tests.

The [model and replay map](../../docs/development/work/formal-models/README.md)
connects rule changes to the Lean proofs, scenarios and implementation
fixtures that exercise them.

## Run

Use Node 26, Java 21, Python 3.14+, and the repository's Rust toolchain.
The npm lock pins Quint to 0.35.1. Before the first TLC check, `verify_quint.py`
downloads Apalache, checks the archive's SHA-256, and installs it under `QUINT_HOME`
(default `~/.quint`). Later runs reuse the installed distribution.

```sh
npm ci --prefix formal/quint --ignore-scripts --no-audit --no-fund
python tools/verify_quint.py
cargo test --locked -p hoimin-core --test quint_budget --test budget_model \
  --test quint_itf --test quint_report --test report_model
cargo test --locked -p hoimin-core --lib machine::quint_completion::
```

After model changes, regenerate expected histories with
`python tools/verify_quint.py --update`. The local editing shortcut
`--simulate-only --update` does not require Java and does not run TLC.
Ordinary `cargo test` uses committed fixtures without requiring Node or Java.
The reader removes fully qualified variable namespaces, rejects name collisions,
and interprets ITF integer/set encoding. It does not calculate expected policies.

`tools/verify_quint.py` owns the model registry, tool invocation and freshness
checks. CI partitions the registry into four jobs. To rerun a CI partition
locally, pass `--shard INDEX 4` with the job's one-based index. Quint Connect
and the Rust replays run once in a separate job. Each model generates four random
histories (seed 1172, 24 transitions, 20 samples). Named scenario actions
normally generate 12-transition histories (24 for active worker schedules):
`Report.interleavedStep` starts two mutants, rejects premature finish, and finishes them in reverse order;
`Completion.gapStep` completes four requests in reverse order;
`Completion.wrongKindStep` attempts a wrong kind before a generic failure;
`Completion.cleanupStep` retries a cleanup while a completion gap is open.
`Completion.retireGapStep` retires the missing request, opens a second
gap, closes it and retries both kinds of consumed IDs.
These schedules constrain inputs and reuse the same model transitions to compute
expectations. They avoid depending on chance to cover these paths.

The simulation-only `database_isolation` model covers the project-side
contract in [#1268](../../docs/development/work/database-isolation/README.md).
It separates startup, commit, readback, reset, drain and disposal. The
negative control skips the baseline reset. Deterministic tests also share
a cell and retain a timed-out write. Terminal cleanup success and reported
leaks intentionally end the trace. A baseline failure or timeout stops
without scoring. Six directed schedules and four samples feed the
[Lean session replay](../../docs/development/work/database-isolation/README.md#database-phase-and-private-rows).
The proof covers fresh starts, private reads, closure after a failed
reset and quiescence at release. The paired tests compare preallocated
cells with managed handles when worker zero resets before peer admission.
A separate test shows why early peer admission cannot be projected
onto the preallocated model.

The companion `managed_environment` simulation separates reservation,
hook completion, admission, child exit, global drain and per-handle
destruction. It covers lazy allocation, shared shutdown after partial
setup, quarantine and destruction failure. Its negative control admits
an unseeded handle after the baseline. The `peerFailureStep` schedule
fails a reset while another worker is running. `lateExitStep` records
a nonzero exit from that worker after stop. `peerResetStep` fails two
concurrent resets on opposite sides of stop. Four baseline schedules
cover nonzero exit, timeout, memory exhaustion and a process limit before
the first mutant. The [scoring proof](../../docs/development/work/database-isolation/README.md#resource-limits-reuse-and-scoring)
connects resource limits, reuse and the exact score. Lean checks
all eleven ITF histories against the scheduler and pool, including every intermediate
snapshot. A drained pool with unused slots can settle. A destroy still
waiting for its receipt prevents settlement even after every command has
been spent. See [unused workers](../../docs/development/work/database-isolation/README.md#unused-workers-and-scheduler-results)
for the two regression cases and [worker shutdown](../../docs/development/work/database-isolation/README.md#worker-shutdown)
for the proof boundary and the paired reset fixture. Keep these checks
aligned with reservation, shutdown and cleanup authorization in
`crates/hoimin-cli/src/process/{environment,mod}.rs`.

The [joint report tests](../../docs/development/work/database-isolation/README.md#candidate-events-and-the-final-summary)
pair managed activations with `ReportModel`. Both announcement orders
and both return orders are possible for the overlapping probes.
Reporting the wrong worker can leave both models individually safe.
The CLI fixture checks each candidate, committed row, termination and
summary against the [Lean projection](../HoiminOracle/HoiminOracle/ManagedEnvironmentOutcomes.lean).

The managed tests separate registry sealing from process admission.
`sealedOwnerTest` keeps an already reserved worker alive after its
waiter leaves. Three tests withdraw permission between the hook and
test. The [admission proof](../HoiminOracle/HoiminOracle/ManagedEnvironmentAdmission.lean)
uses the two sets of lock and clock observations. An internal Rust
fixture checks the [22 cases](../HoiminOracle/corpus/environment-admission.jsonl).
The [completion tests](../../docs/development/work/database-isolation/README.md#when-a-managed-test-leaves-a-reusable-lease)
distinguish a nonzero test exit from a failed hook, and insert supervisor
failures between the two checks for reuse. A late reap failure can
affect the next call even if the first one already accepted the result.
The [reuse proof](../../docs/development/work/database-isolation/README.md#repeated-reservations-of-one-handle)
pairs resets with earlier returns in each worker history. The reset
fixture starts with a real baseline on the same handle.
The [first batch checks](../../docs/development/work/database-isolation/README.md#from-supervisor-registration-to-the-first-destroy-batch)
release an unpolled registration between shutdown loads, then compare
an expired poll with a funded one. A detached task or a live destructor
can still block a quiet pool.

Four simulations follow competing calls on two workers.

- [`environment_contention`](../../docs/development/work/database-isolation/README.md#competing-reservations-and-unread-results)
  separates registration, first poll, claim, publication and guard
  release. Four tickets include a peer and two competitors for one
  owner. Tests also compare the original destroy request and the
  worker-ordered handoff of sparse keys.
- [`environment_supervisor`](../../docs/development/work/database-isolation/README.md#shutdown-during-supervisor-destruction)
  separates the cancelled request from its supervisor's registration.
  Sixteen schedules and four samples cover the first lifecycle load,
  release between polls, expiry and repeated shutdown calls. The driver also compares
  the [requests-only counterexample](counterexamples/environment_supervisor_requestsOnlyStep.itf.json)
  against the saved violation. Lean checks both kinds of trace.
- [`environment_interruption`](../../docs/development/work/database-isolation/README.md#when-the-owned-task-itself-is-lost)
  distinguishes dropping a waiter from losing the task that must
  publish its result. A lost publication can block reuse at zero activity.
- [`environment_sticky`](../../docs/development/work/database-isolation/README.md#reservations-after-a-supervisor-failure)
  inserts a permanent supervisor failure between the two loads that
  determine reuse. Directed schedules reach the simultaneous late
  successes and the longest prefix omitted by random sampling.

Two more simulations extend shutdown. [`environment_orphan`](../../docs/development/work/database-isolation/README.md#when-the-destroy-task-disappears)
allows cleanup to outlive its waiter. Losing the task itself can
leave a registration permanently unresolved.
[`environment_backend`](../../docs/development/work/database-isolation/README.md#when-a-queued-close-retains-the-permit)
checks the shared deadline and the separate lifetimes of a shutdown
owner, a queued job and a running backend call. Lean replays every
recorded intermediate state of all five simulations.

The `environment_selection` simulation separates plan verification,
project reload, capture of the working copy and live recheck from the
first reservation. It can close without a handle. Submission for
disposal requires both process and output completion, in either order.
The negative controls skip the seed or consult only the last observation
of a restored file. The [selection proofs and fixtures](../../docs/development/work/database-isolation/README.md#selection-and-first-reservation)
check repeated reads, snapshot selection and the exact admission gates.
Lean replays every field of four sampled traces and 14 directed ones.
The simulation copies the project, hook and seed for every selector.
Plain runs omit explicit fingerprint inputs but still compare the
original files to the copy before publication and again after worker
creation. `plainDriftStep` reproduces a restored seed that differs from
the pending copy. `restoredOriginalStep` restores the copied contents
before publication. The Rust fixtures also exercise excluded dependencies
and ordinary explicit fingerprint files.

The `environment_disposal` simulation refines the destroy transition for
two leases. It separates registration, the pre-spawn cutoff, child start,
completion and loss of a waiter. One acquisition of the shutdown lock
permits a single batch. A cutoff restores the individual command for a
later caller. The [registration proof](../../docs/development/work/database-isolation/README.md#why-one-grant-can-represent-a-registry-walk)
allows the first child to launch while the caller registers the
second ID. `tornReadTest` observes the partial batch if a reader
bypasses the registry mutex. The `partialRetryStep` schedule preserves a failed peer
while another caller submits the deferred command and leaves before
launch. In `rejectionStep` one command fails before spawn and the other
hits two deadlines before failing the same way. Both commands finish
with zero launches and only the expired command is resubmitted.
The `faultStep` simulation allows a registered task to invalidate
reaping or output evidence. The `reapLossStep` and `outputLossStep`
schedules leave one failed and one deferred command. Further observations
and a new lock owner cannot restore the missing evidence. The
[Lean retry proof](../HoiminOracle/HoiminOracle/EnvironmentRetry.lean)
covers arbitrary continuations, including publication by an admitted peer.
`canSettle` and `canClear` distinguish a possible final disposition
from a possible empty issue list after drain. The [reachability checks](../../docs/development/work/database-isolation/README.md#which-partial-states-can-still-finish)
preserve earlier failures even if every remaining hook succeeds.
The `freshAdmissionTest` and `validationOrderTest` schedules exercise
the two deadline reads around argument validation. A new cleanup grant
replaces the old token, start gate and deadline. See the
[admission fixtures](../../docs/development/work/database-isolation/README.md#refreshing-admission-on-each-cleanup-attempt)
for the corresponding Rust barriers and Lean proof.
The joint `transferTest` takes a drained `managed_environment` state
through a cutoff, a rejected peer and a successful retry. Its controls
reject premature transfer, an unused second worker in the two-ID batch
and a cutoff that consumes the abstract destroy. The
[Lean handoff](../HoiminOracle/HoiminOracle/EnvironmentHandoff.lean)
also covers empty batches and gaps in the worker numbering.
The [whole-pool replay](../../docs/development/work/database-isolation/README.md#replaying-all-worker-ids-together)
preserves interleaved publication order across all IDs. In
`emptySelectionTest`, every destroy has started but neither has finished.
The eligible list remains empty through a later missing receipt.
The `repeatedCutoffTest` and `progressAfterDetachTest` schedules compare
remaining work before and after retries. Lean proves a
[bounded continuation](../../docs/development/work/database-isolation/README.md#conditions-for-shutdown-to-finish)
when funding and results are available, and a repeatable cycle if
every grant expires. A separate [bound for all prefixes](../../docs/development/work/database-isolation/README.md#a-bound-for-every-accepted-prefix)
counts each batch grant once. The simulation tracks grants, individual
cutoffs and local steps. A rejection settles an ID in one local step.
The Lean replay reconstructs all three counters from the ITF histories.
The [infinite-history theorem](../../docs/development/work/database-isolation/README.md#infinite-shutdown-histories)
also handles unbounded gaps between phase changes. Polling forever
and expiring every new grant violate different premises.
The `pipePairTest` checks that identical incomplete receipts can accompany
different workspace cleanup decisions. It compares the join of each
output collector independently of the pipe timeout. See the
[paired collector checks](../../docs/development/work/database-isolation/README.md#pipe-timeout-and-workspace-cleanup).
The `pollStep` schedule samples the registry while a competing shutdown
call waits for the lock. `Awaiting` covers registration through publication.
`Unknown` records a lost receipt after launch. A poll updates only the
observation count and the last snapshot. In `handoffStep` two successive
lock owners time out on the same registration. Only the task's own
pre-spawn cutoff returns that command to the next batch. Lean replays
all ten ITF histories. For arbitrary finite pools it proves that
competing reads preserve the registry and that every pending receipt
must settle before the next submission. Keep these checks aligned
with `Pool.shutdown` and `Pool.submit_pending` in
`crates/hoimin-cli/src/process/environment.rs`.
The snapshot associates each outstanding
ID with its cause, including timeouts and incomplete output. Tests reject
exchanged IDs, erased causes and a hook that inherits the first test's
output policy. The diagnostic tests enumerate two effect IDs, a missing
reply and both matching and unrelated replies. They reject early release,
a second attempt after a lost reply and duplicate deferral reasons.
The [report tests](../../docs/development/work/database-isolation/README.md#from-the-registry-to-the-diagnostic)
follow the same workers through retry, replace the pending issues
before dispatch and reject changes to a message awaiting a reply.
The [finalization cases](../../docs/development/work/database-isolation/README.md#cancellation-and-finalization)
check that accepted cancellation survives archive and diagnostic failures.
They also check that library errors remain observable and that an earlier
cleanup receipt cannot suppress a later deferral.
The [final output replay](../../docs/development/work/database-isolation/README.md#final-output-and-cleanup)
covers the interval between accepting a machine event and returning
from the loop. Negative controls lose an interrupt on output failure
or allow a second removal attempt during recovery.
A deliberately broken observer forgets
an earlier failure. The [disposal replay](../../docs/development/work/database-isolation/README.md#disposal-replay)
checks the Lean observation contract against actual child processes.

For a model-to-implementation mismatch, see the developer skill
[Shrink a failing contract trace](skills/shrink-contract-trace/SKILL.md).
For a new local installation, link it from the repository root.

**Codex**

```sh
mkdir -p .agents/skills
ln -s ../../formal/quint/skills/shrink-contract-trace .agents/skills/shrink-contract-trace
```

**Claude Code**

```sh
mkdir -p .claude/skills
ln -s ../../formal/quint/skills/shrink-contract-trace .claude/skills/shrink-contract-trace
```

Logs and resource statistics go to `_build/`. The POSIX process-tree guard limits
commands to 20 seconds by default and 2048 MiB RSS. The `PyPIPublication`,
`ReleaseTagReservation` and `GitHubReleasePublication` TLC searches each
have a 45-second limit covering Apalache startup and model checking on CI.
TLC uses one worker and a 1 GiB heap by default. The 119,188-state
`SmokeReportWire` search has a 45-second limit. Apalache stays resident
while TLC runs, so this search limits each JVM's heap to 512 MiB within
the same process-tree RSS limit.
The models run sequentially. Timeout, memory exhaustion, syntax errors and missing
Java never count as successful negative-control detection. If the guard
cannot inspect the command's process tree, it reports the failure on stderr
and records `monitor_error` in the statistics. Freshness checks preserve
expected states and remove only generator metadata.

The three disk configurations use `verifyStep` for TLC and `step` for ITF
generation. Both call the same admission and lifecycle transition; `verifyStep`
keeps only `op`, `arg`, `root`, and `accepted` at their initial values. These four
fields record the preceding input and its acceptance for replay; neither the
transition nor `Safety` reads them. Thus TLC still explores every lifecycle
transition, including rejected inputs, without multiplying states by input history.
The negative disk control uses the same projection. Bounds and resource limits
are unchanged; committed ITF files retain their complete input records.

## Models and implementation correspondence

The Linux CI workflow runs the release artifact replays even when the change
planner omits formal checks. The planner selects model checking, live Connect
checks, Rust replays and Lean audits independently. Changes affecting packaging
or the Lean audit also select the release model correspondence tests.
See [CI selection](../../docs/development/ci/index.md#selecting-checks). Workflow lint independently
checks that the jobs still list the expected generators and replays. The
pinned Action and Twine replays require the optional dependencies described in
their model sections. [CI workflow](../../.github/workflows/ci.yml).

### Release counterexamples

The release pipeline expects wheel bytes admitted by `SHA256SUMS` to reach
publication with their build attestations, and the checksum manifest to cover
the SBOM and asset bytes that assembly validated. The cases below record where
the local replays observed different behavior. The archive and write cases
also record failure boundaries that matter when callers retry. Each model
section gives the cases, assumptions and proofs behind its observation.

| Surface | Trigger and observed result | Evidence and limits |
| --- | --- | --- |
| PyPI artifact inspection | With the previous inspection, a ZIP containing two wheels and a metadata 404 authorized upload. Twine accepted the two wheels and left a partial index release. The inspection CLI now checks the full staged inventory before authorizing upload. | `internal-fixture`. The replay supplies local index replies and checks the real CLI's output. The historical transport result is reproduced by running Twine directly. [Artifact handoff](#downloading-the-pypi-publication-artifact) · [Upload replay](#preparing-and-retrying-wheel-uploads) |
| PyPI build attestation | A correctly named but malformed or unrelated build proof previously passed the check on an absent release. Inspection now verifies every staged proof against its wheel, its original build workflow, and the release commit before allowing upload. | The local replay covers corrupt bytes, a different wheel or digest, a different predicate, and signature or source-commit rejection. [Artifact inspection](#downloading-the-pypi-publication-artifact) |
| GitHub Release publication retry | A lost publish response previously failed the job after the release became public. A rerun could also succeed for a published release with missing or different assets. The job now verifies the published state and asset digests on recovery. | The replay runs the workflow script against a local GitHub CLI double, with controls for rejected writes and unavailable reads. [Publication replay](#github-release-draft-publication) |
| GitHub Release draft repair | Reuploading every file could delete a verified draft asset, and a failed upload could leave all files stored without letting the job proceed. The job now retains matching files and checks the complete remote inventory after an upload. | Replays cover missing assets, `starter` assets, changed bytes, rejected listings, and a response lost after storage. [Draft repair replay](#github-release-draft-publication) |
| GitHub Release draft creation | A failed initial lookup could trigger draft creation, and losing the create response could fail the job after the draft was saved. Creation now requires a complete inventory with no match for the reserved tag. A fresh inventory read can recover a saved draft. | Replays reject a duplicate tag across pages, a malformed release ID, and an incomplete response even when the partial output contains valid JSON. [Draft creation replay](#github-release-draft-publication) |
| Release artifact handoff | Fixed artifact names could conflict with retained uploads when a job ran again. The release workflow now names uploads by producing attempt and downloads the exact IDs emitted by its dependencies. | Lean and the pinned download action cover earlier outputs retained across partial reruns, missing IDs, and expired archives. [Artifact handoff replay](#release-artifact-handoff) |
| PyPI wheel identity | Previously, changing a wheel after SHA-256 validation could stage bytes that differed from the approved manifest, even through the outer attestation staging command. Preparation now verifies the copies against the original manifest and checks their metadata before releasing them to attestation. | `internal-fixture`. Replays change real wheel bytes, with and without replacing the source manifest, and inspect the result before attestation. [Wheel preparation](#pypi-wheel-preparation-directory) |
| SBOM finalization | With a shared temporary pathname, the first call could publish bytes written by the second call after the first had validated its own document. The finalizer now gives each distinct report and asset name pair its own stage. | `internal-fixture`. Two calls share a version, platform, kind and output directory. The replay orders real validation and file operations at the write and rename boundaries. [SBOM finalization](#sbom-finalization) |
| SBOM manifest assembly | Replacing an SBOM or companion asset after validation could add unchecked bytes to the manifest. Assembly now rehashes the files and requires the digests from validation. | `internal-fixture`. The replay replaces and truncates files between validation and hashing. [SBOM assembly](#sbom-assembly-and-manifest-verification) |
| GitHub Release asset handoff | A file changed after local verification could be uploaded and published. The job now compares the required assets on the draft with the verified digests before publication. | `internal-fixture`. The local replay changes an archive or the manifest after the actual verifier runs and returns uploaded digests through a GitHub CLI fixture. [GitHub Release publication](#github-release-draft-publication) |
| Release version writes | Previously, writing through hard-linked `Cargo.toml` and `uv.lock` could restore the old Cargo version. The updater now installs independent drafts by pathname. | A replay starts with a valid TOML document shared by the two paths and verifies both outputs after update and retry. [Version writes](#release-version-writes) |
| Version fields in TOML examples | The former text substitutions could update examples and leave the manifest versions unchanged. The updater now edits the TOML fields identified by the parser. | A CLI replay checks the fields, both lockfiles, and the preserved multiline examples. [Version writes](#release-version-writes) |
| Overlapping version updates | Two simultaneous updates previously could report success with mixed versions. A checkout lock now rejects a competing invocation during preparation and installation. | A subprocess replay pauses after the first replacement and checks the competing call and its retry against Lean. [Version writes](#release-version-writes) |
| Release version retry | An interrupted direct write previously removed dependencies from a parseable `Cargo.lock`. A failed staged transfer now preserves all four originals. | Replays inject truncated writes and faults around replacement, then compare the retry with an uninterrupted update. [Version writes](#release-version-writes) |
| Standalone package | A ZIP writer can close successfully after a short notice read. The release command now verifies member names and uncompressed fingerprints in a private candidate before replacement. | Production replays cover shrinkage, growth, equal-size edits in ZIP and TAR, and reported close or replacement failure. [Archive reads](#standalone-release-packaging) |
| Wheel staging retry | Previously, a transfer failure could leave a wheel fragment that survived a retry with no matching sources. The CLI now replaces a wheel only after the full transfer succeeds. | `internal-fixture`. The retry replay starts with a readable wheel source and checks the platform SBOM command after the failed transfer and empty retry. [Wheel staging](#wheel-staging-after-standalone-packaging) |
| Checksum manifest write | A transfer fault before the first byte emptied an existing `SHA256SUMS` in the direct writer. The command now stages the bytes before replacing the manifest. | `internal-fixture`. The replay injects the same transfer fault into the command and inspects the preserved manifest. [Manifest writes](#writing-and-verifying-sha256sums) |
| PyPI staging retry | A process exit during a copy could leave a fragment at the destination and block retry. Both staging commands now publish only a complete private directory. | Replays cover a partial copy, process exit before and after publication, a competing owner, and refusal to remove a private draft. [Wheel preparation](#pypi-wheel-preparation-directory) · [Attestation staging](#staging-verified-wheels-for-pypi) |
| Sequential PyPI dispatches | If the second inspection sees a stale 404, Twine stops on the first duplicate. The verification job now checks whether all original wheels and both attestations can be reused in that same dispatch. | `internal-fixture`. The CLI and pinned Twine run against a local index fixture. Hosted index visibility is an input to the replay. [Publication replay](#concurrent-pypi-publication) |

The filesystem schedules and external responses in this table are fixtures.
They establish the behavior for those premises. The release models include
separate negative controls for admission order, artifact completeness,
concurrent file identity, and publication retries. The proof and replay commands
under the linked sections show the evidence for each boundary. The targeted
Python replays below exercise the file changes and the conditional PyPI cases
using the original release entry points.

```sh
uv run --frozen --no-sync pytest -q \
  tests/test_pypi_provenance.py tests/test_sbom_finalize_oracle.py \
  tests/test_sbom_assembly_oracle.py tests/test_release_package_oracle.py \
  tests/test_release_manifest_write_oracle.py tests/test_release_version_write_oracle.py \
  tests/test_release.py \
  -k 'stage_checks_copied_wheel_against_available_attestation or validated_candidate_replaced_with_invalid_document or companion_asset_replaced_after_validation or verify_accepts_manifest_of_replaced_graph or zip_early_eof_keeps_short_chunk or transfer_failure_before_first_byte or shared_manifest_and_lock_keep_the_last_path_plan or asset_changes_after_verification_and_is_published'
uv run --frozen --no-sync --with 'twine==7.0.0' pytest -q \
  tests/test_pypi_upload_transport_oracle.py \
  -k 'third_wheel_and_proof_are_missing or orphan_build_proof or publish_only_sidecar or serial_dispatches'
```

### Release tag reservation

`ReleaseAncestry` models the check that precedes a tag proposal. It explores
a five-commit graph with a divergent branch and a merge. Fetch can fail or
leave shallow boundaries. A visible path proves ancestry. A negative
comparison permits a skip only when the candidate can reach no shallow
boundary. A cut on another branch has no bearing on that decision. The
negative control treats a negative comparison as conclusive after a
successful fetch and skips a real descendant whose parent path is hidden.

The [Lean ancestry model](../HoiminOracle/ReleaseOracle/ReleaseAncestryModel.lean)
proves these path properties for an arbitrary parent relation with omitted
edges at shallow boundaries. Eight generated cases build the graph in local
Git and compare the verdict with `follows_commit`. A separate test starts with
a shallow origin that lacks a parent object and invokes `reserve_tag`.
[`git fetch --unshallow`](https://git-scm.com/docs/git-fetch) can finish with
only the history the shallow source has. Git treats listed shallow commits
as roots during traversal. [Git shallow history](https://git-scm.com/docs/shallow).

```sh
formal/quint/node_modules/.bin/quint test formal/quint/release_ancestry_test.qnt \
  --main=ReleaseAncestryTest --backend=typescript --seed=1172
(cd formal/HoiminOracle && lake exe generate_release_ancestry -- --check corpus/release-ancestry.jsonl)
(cd formal/HoiminOracle && lake exe generate_release_ancestry -- --sensitivity)
uv run --frozen --no-sync pytest tests/test_release.py -k 'ancestry or shallow'
```

`ReleaseTagReservation` models three reservation jobs for two commits on
the same history. It covers the remote read, version proposal, ref
advertisement, atomic application, lost response, retry, and final tag lookup.
The normal step uses the
[release workflow's concurrency group](../../.github/workflows/release.yml)
to serialize jobs for a single main-push SHA. Jobs releasing different commits
can overlap. The model uses two attempts in place of five, and ordered integers
in place of stable version tuples. A lost response represents a completed push
process that returned failure after writing the refs. A timeout can leave
the commands pending on the server while the client reads, retries, or exits.
Each late receive uses the old values sent with its original commands. The
reservation listing and push advertisement can see either or both updates
from the latest two-ref transaction. Earlier tags remain visible. The
general exploration assigns idle jobs in start order to avoid exploring
renamings of the same schedule. Git allows a concurrent reader to see only
part of a ref transaction. [Git ref transactions](https://git-scm.com/docs/git-update-ref).

The [Lean push model](../HoiminOracle/ReleaseOracle/ReleaseTagPushModel.lean)
proves that changing the state ref to a different commit requires a matching
lease and that an accepted push preserves existing version tags. It also
captures Git's treatment of an unchanged destination ref. If the state ref
already points at the requested commit, Git can omit its update and create an
unused tag even though the request observed an older state ref. The split
transition retains the commands selected at advertisement. If a competing
push changes the expected old value of any sent command, the whole receive is
rejected. An omitted state ref retains its current value, including an advance
after advertisement. With no intervening change, Lean proves that the split
transition agrees with the single push step. It also proves that a successful
retry moving the frontier to the requested commit invalidates a delayed
frontier update sent with an earlier lease for that same commit.

The Lean-generated corpus checks fourteen cases against local bare Git
repositories. A [pre-receive hook](https://git-scm.com/docs/githooks#pre-receive)
records the old and new values sent by the client and runs intervening pushes
before the first transaction applies. In one case the retry installs the same
tag. In another, a release of the older commit advances the state and the
retry installs a higher version while the original proposed tag stays free.
The test compares the emitted commands, success or failure, and the resulting
refs. Fixtures exercise Git directly with lightweight tags at the receive
boundary.

After a push times out, `reserve_tag` reads the remote again before another
push. That read also runs when the last push attempt times out. Lean proves
that observing the requested commit's tag recovers the reservation at any
remaining budget, and that retry requires both observed absence and budget.
Six Lean-generated cases replay the ordering in local repositories with a
timeout injected at the client boundary. A failed recovery read propagates
the error and prevents another push. The tests shorten the attempt limit and
do not wait for the subprocess deadline.

When a listing shows a release state ref but lacks a stable tag for that
commit, `reserve_tag` spends one attempt on the observation and reads again
before choosing a new version. A visible tag for the requested commit can
still be reused. A listing with only legacy tags can still be used when the
release state ref is absent. Lean proves that a proposed version requires a
tag for the observed state ref, if present, and exceeds the greatest listed
version. Five Lean-generated cases replay the production CLI helper against
local bare Git. They separate the older update into two Git operations to
control which refs `ls-remote` sees.

The `assumesFrontierCompleteStep` negative control proposes a lower version
after the older state ref becomes visible and before its higher tag appears
in the listing. The later push has a valid lease and would advance the state
ref while leaving the greatest version on the older commit.

The `overlappingSameCommitStep` negative control removes SHA serialization.
One clean checkout prepares a low tag for the newer commit. A second job
reserves the older commit at its higher version floor. A third job reserves
the newer commit at the next version. The first job then creates its original
tag because the shared state ref already points at the newer commit. In a
local bare Git repository, `reserve_tag` returned `v2.0.0` for the older
commit, then `v2.0.1` and `v1.0.0` for the two reservations of the newer
commit. The workflow's same-SHA concurrency group excludes this schedule
from the normal model. The model also retains the separate witness with
different local manifest floors.

The `reselectsLateCommandsStep` negative control drops the transmitted state
update when a late receive sees that the retry has reached the same commit.
This would create the original lower tag after the retry created a higher
tag. The correct receive rejects the stale lease in the original commands.

```sh
formal/quint/node_modules/.bin/quint test formal/quint/release_tag_reservation_test.qnt \
  --main=ReleaseTagReservationTest --backend=typescript --seed=1172
formal/quint/node_modules/.bin/quint run formal/quint/release_tag_reservation.qnt \
  --main=ReleaseTagReservation --step=overlappingSameCommitStep --invariant=Safety \
  --backend=typescript --seed=1172 --max-steps=8 --max-samples=1
formal/quint/node_modules/.bin/quint run formal/quint/release_tag_reservation.qnt \
  --main=ReleaseTagReservation --step=reselectsLateCommandsStep --invariant=Safety \
  --backend=typescript --seed=1172 --max-steps=10 --max-samples=1
formal/quint/node_modules/.bin/quint run formal/quint/release_tag_reservation.qnt \
  --main=ReleaseTagReservation --step=assumesFrontierCompleteStep --invariant=Safety \
  --backend=typescript --seed=1172 --max-steps=10 --max-samples=1
(cd formal/HoiminOracle && lake build +ReleaseOracle.ReleaseTagPushModel:o)
(cd formal/HoiminOracle && lake exe generate_release_tag_push -- --check corpus/release-tag-push.jsonl)
(cd formal/HoiminOracle && lake exe generate_release_tag_push -- --sensitivity)
(cd formal/HoiminOracle && lake exe generate_release_tag_timeout -- --check corpus/release-tag-timeout.jsonl)
(cd formal/HoiminOracle && lake exe generate_release_tag_timeout -- --sensitivity)
(cd formal/HoiminOracle && lake exe generate_release_tag_snapshot -- --check corpus/release-tag-snapshot.jsonl)
(cd formal/HoiminOracle && lake exe generate_release_tag_snapshot -- --sensitivity)
uv run --frozen --no-sync pytest tests/test_release_tag_push_oracle.py
uv run --frozen --no-sync pytest tests/test_release.py -k 'tag_push_timeout or partial_ref_listings'
```

### Release artifact handoff

The three platform build jobs and the validation job give uploads names
scoped to the producing attempt and expose the returned artifact IDs.
Validation downloads one ID per platform step. The smoke, attestation,
and publication jobs each use the ID from validation. A partial rerun
keeps the job outputs of dependencies that are outside that rerun.
[Release workflow](../../.github/workflows/release.yml) ·
[GitHub rerun behavior](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/re-run-workflows-and-jobs).

The pinned downloader warns when a request for several IDs finds only a
subset and proceeds with the available artifacts. Each required platform uses
a separate download step, so an unavailable ID fails that step. The workflow
passes an invalid ID when a successful producer supplies an empty output,
which fails before the action can select any archives.
[Pinned downloader](https://github.com/actions/download-artifact/blob/9000827ccba6bdab643e8b6fd33ac0654aef8333/src/download-artifact.ts).

Lean proves that rerunning one producer preserves other outputs, every
successful download uses its producer's recorded ID, and a sequence of
successful downloads covers all required producers. Ten generated replays
exercise the workflow's download inputs and upload names with scripted
job outcomes. The optional upstream replay runs the pinned action against
those inputs and a local artifact inventory. Quint explores two representative
builders and detects a variant that accepts a partial batch.
[Lean model](../HoiminOracle/ReleaseOracle/ReleaseArtifactHandoffModel.lean) ·
[Workflow replay](../../tests/test_release_artifact_handoff_oracle.py).

Validation checks each builder's SHA-256 before extracting its ZIP into a
separate directory. Each directory must contain the standalone archive,
wheel, and both SBOMs for that builder's platform. Assembly writes the joined
inventory and `SHA256SUMS` into a draft and installs the directory after the
SBOM and checksum checks pass. The
[platform assembly model](platform_artifact_assembly.qnt) exercises receipt
and inventory errors. Its negative control accepts swapped Windows and Linux
archives because their combined filenames still match the release. Eight
Lean-generated cases replay the real workflow and compare its result with
the previous shared destination.

Assembly checks that each opened input is a regular file with the identity
seen at inspection, then copies from that open handle. The
[input opening model](release_assembly_input.qnt) allows the path to change
before inspection, before open, and after open. It detects both copying a
replacement and waiting on a named pipe. Lean proves that acceptance requires
matching regular-file identities. Generated cases exercise the assembler with
an unchanged input, a same-content replacement, a missing file, and a
directory at the input path. Ordinary SBOM and checksum checks still apply to
the staged bytes.

The [assembly recovery model](release_assembly_recovery.qnt) covers a
reserved staging directory, the parent and draft leases, and exclusive
installation. The next attempt can reclaim an abandoned partial copy or
checksum draft. A live lease prevents reclamation. The installer preserves
a destination created while assembly was in progress. Six Lean-generated
cases interrupt the real assembler before, during, and after installation
and check the next attempt's result and directory contents.

Cleanup can also fail while returning from an installation. The two
schedules `installedRetryStep` and `collisionRetryStep` fail the first
cleanup operation after an exclusive rename succeeds or encounters an
occupied destination. In both cases the next lease holder must reclaim
the stage before reporting that the destination exists. The installed
directory or the contender stays in place. A second cleanup failure
during recovery leaves its own remaining work. The negative control
reports an occupied destination while an unpublished draft remains.

For sampled runs, `preparedStep` guides writer A to a ready draft, then
allows the usual choices of publication, competition, failure and exit.
This reaches failures after a successful installation that can be rare
when another writer can occupy the destination from the initial state.
The default `step` samples the distinct successors of the current state,
including the state itself. Scripted actions use the same operations and
require a state change at each enabled operation.

The [Lean transition model](../HoiminOracle/ReleaseOracle/ReleaseRecoveryTrace.lean)
tracks the writer in each lease-holding phase. It proves that any finite
sequence of operations preserves an occupied destination and leaves an
unrecognized stage untouched. A busy draft prevents both reclamation and
a cleanup failure from that operation.

`RecoveryTrace.history_safe` proves the phase and lease conditions by
induction from the initial state. During preparation the draft lease must
be available and the output cannot already be installed. Cleanup requires
an occupied destination. After a successful rename only the marker, an
empty directory or no stage can remain. A failure requires work left to
reclaim, while publication and destination-exists reports require the
stage to be gone.

The [retry proof](../HoiminOracle/ReleaseOracle/ReleaseRecoveryRetry.lean)
connects these individual operations to `AssemblyRecovery.retry`. After
any finite history, a new caller can run the prescribed retry in at most
14 state changes if there are no further faults, competing operations or
lock changes. A held parent returns busy without a state change. Otherwise
the caller acquires the parent and either refuses the stage or reclaims it
before checking the destination. Lean proves the decision and final stage,
output and lease state agree with the single-call model. A disabled action
would invalidate the proof. An interrupted checksum with a free destination
attains the bound in both Lean and Quint. The unrestricted schedule still
allows indefinite stuttering.

The [progress proofs](../HoiminOracle/ReleaseOracle/ReleaseRecoveryProgress.lean)
allow arbitrary choices among the enabled operations.
They count changes to the full state, skipping steps that leave it unchanged.
The following bounds apply to any interval containing at least 17 changes.

| Goal | Conditions on the interval | Latest change |
| --- | --- | --- |
| The parent lease is free | Any legal transitions, including interruptions and cleanup failures | 17 |
| A writer reports publication or an occupied destination | No interruption or cleanup failure, the draft lease stays available, and no unrecognized stage appears | 17 |

A competitor may create the destination in either case. The
[Quint tests](release_assembly_recovery_test.qnt) follow all paths that
still have work pending. Some remain after 16 changes and none after 17.
Both bounds are attained when a writer recovers an abandoned checksum
draft and later loses the rename to a competitor. The lease bound starts
with the parent already held and counts the release of a busy draft.
The reporting bound starts with both leases available and counts the
parent acquisition instead.

For infinite runs, Lean derives eventual release if the state keeps
changing and eventual reporting if the second row's conditions also
hold from some point onward. Two counterexamples show why these premises
matter. A stalled writer can hold the lease forever. A writer that exits
after every acquisition keeps changing the state without ever reporting
an outcome. These are model bounds. They give no wall-clock deadline
or guarantee that a particular writer will acquire the lease.

Six [strict assembly replays](../../tests/test_release_artifact_handoff_oracle.py)
exercise 22 calls against real directories. Each starts with a partial
archive, a checksum draft or an unrecognized stage, with or without an
existing destination. A separate process invokes the assembly CLI while
the test holds the parent lease, both leases or the draft lease. The
parent error takes precedence when both are held. After releasing the
locks, the test calls `assemble_platform_artifacts` directly. The replay
checks the reported error, the names, identities and bytes of retained
entries, and the checksums of any newly published release. The fixture
sets up the initial files and leases directly. It does not measure lock
timing or reproduce an actual process crash.

To run only these cases from the repository root, use
`uv run --frozen --no-sync pytest tests/test_release_artifact_handoff_oracle.py -k assembly_lease_retry`.

The [ITF checker](../HoiminOracle/ReleaseOracle/ReleaseRecoveryITF.lean)
replays four sampled traces and seven named schedules. It compares the initial
state and each successor with the complete Quint record, including the
owner, first output and foreign-stage flag. The seven schedules must also
visit their checkpoints in order and reach the expected final state.
`successfulPublicationStep` finishes cleanup and reports publication.
In `recoveryFailureStep`, B fails to remove the empty stage left after
unlinking the marker. A retries and reports its earlier installation.
In `busyRetryStep`, B acquires the parent lease while the checksum draft
is busy. Once the draft lease is released, B reclaims the stage and starts over.
In `lockedRetryStep`, the draft is still locked when B tries to reclaim it.
The nonblocking check returns `DraftLocked` and releases the parent lease.
B must acquire the parent again after the draft lease is released. Only
then can B reclaim the partial copy and report an occupied destination.
An unrecognized stage yields `ForeignStage` and stays untouched on retry.
The independent draft lock applies to release assembly. PyPI staging uses
the parent lease without this additional lock.
The sensitivity check rejects a change of lease holder, a skipped removal
and a change of destination on retry.

The [recovery graph](release_assembly_recovery_graph.qnt) covers the full
two-writer model. Lean starts at the initial state, applies all 15 events
to every newly discovered state and stops when the queue is empty.
`events_complete` proves that the event list includes every constructor
and both writers. The graph contains 152 states and 602 distinct directed
edges, including self-loops. The [Quint test](release_assembly_recovery_test.qnt)
checks the initial state, uniqueness of the rows, `Safety` and exact equality
of the successor sets used by `step`. It detects both a missing acquisition
and an extra edge that skips acquisition. This checks state sequences for
the finite model. It does not compare action labels, sampling probabilities
or filesystem behavior.

CI checks the graph against Lean and runs the Quint test independently.
After changing the transition model, regenerate the graph with
`lake exe generate_release_artifact_handoff -- --output-graph ../quint/release_assembly_recovery_graph.qnt`
from `formal/HoiminOracle`. Review the changed rows before updating the ITF traces.

An abandoned assembly draft can contain an older `.checksums-stage`.
The [Quint model](release_legacy_checksum.qnt) checks the outer inventory
first, then the inner marker and entries. A refusal leaves both levels
intact. For a recognized directory, recovery removes `SHA256SUMS`, the
marker and the directory in that order before touching the outer asset.
Removing the marker first can strand a payload that the next attempt
must refuse.

The [Lean model](../HoiminOracle/ReleaseOracle/ReleaseLegacyChecksum.lean)
assumes a valid outer marker, available leases and no intervening changes.
`Exits.bound` and `three_exits` establish a tight bound of three exits
immediately after successful inner removals. Exits before a removal and
failures during outer cleanup are outside this bound. `Exits.retry_matches`
relates the final uninterrupted call to `AssemblyRecovery.retry` on the
original draft, including when a contender already occupies the output.

The [Quint test](release_legacy_checksum_test.qnt) runs the inspection
and removal actions against [48 outcomes](release_legacy_checksum_cases.qnt)
generated by Lean. It covers both outer inventory classes, six inner
layouts and four choices of when to stop. If the requested entry is
missing, the call continues. Each row checks the phase, inner remainder
and presence of the outer asset. Regenerate the table from
`formal/HoiminOracle` with
`lake exe generate_release_artifact_handoff -- --output-legacy ../quint/release_legacy_checksum_cases.qnt`.

The [filesystem replay](../../tests/test_release_artifact_handoff_oracle.py)
uses 22 `strict` cases for valid layouts, missing and nonempty markers,
hard links, a directory in place of a payload, extra entries and outer
validation precedence. Fourteen `internal-fixture` cases terminate child
processes after real removals. They cover all seven nonempty selections
of the three exit points with and without a contender. Each observation
checks the surviving names, file identities and contents, and verifies
the checksums of a newly assembled output.

The [Lean model](../HoiminOracle/ReleaseOracle/ReleaseArtifactHandoffModel.lean)
composes the exclusive rename with the private draft cleanup transitions.
`PublicationCleanup.retries_preserve_the_winner` covers any finite sequence
of attempts after the destination becomes occupied. With no intervening
writer, a recognized draft and the required leases available,
`retry_after_failures` proves that the next fault-free retry removes the
remaining stage and reports an occupied destination.

The [generator](../HoiminOracle/ReleaseOracle/Cli/ReleaseArtifactHandoffAuditMain.lean) enumerates
six schedules after installation and ten after a collision. Each schedule
has three attempts. The first two can fail just before removing the private
draft, unlinking the marker or removing the empty stage. Only operations
still needed at that point can fail. The third attempt runs without a fault.
The [internal fixtures](../../tests/test_release_artifact_handoff_oracle.py)
run each schedule through both assembly and PyPI publication. They check
the result, exception context, remaining stage and destination identity
and contents on every attempt.

| First rename | Cleanup fails | Recovery fails on the next attempt |
| --- | --- | --- |
| Installs the approved draft | The caller gets a cleanup error. The output stays installed. | The caller gets a cleanup error before the destination check. |
| Encounters a late contender | The cleanup error retains `FileExistsError` as its context. The contender stays in place. | The new cleanup error has no collision context. |

Negative controls report success too early, lose the original collision,
check the destination before recovery, undo an installation, or overwrite
the winner on retry. The fixtures inject exceptions at operation boundaries.
They exclude partial effects inside an individual filesystem operation,
other writers during recovery and failures while releasing the lease.

Assembly records its draft directory's device and inode in the staging
marker. It checks that identity before renaming the draft, on the published
path before reporting success, and before reclaiming a recorded draft.
The [ownership model](release_assembly_ownership.qnt) separates the precheck,
the rename, and confirmation. A directory change between those operations
can leave an output visible, but a mismatching confirmation fails the
operation. Recovery preserves a draft with a mismatching receipt. Lean cases
exercise the actual assembler with replacements immediately before and after
installation. Empty markers from previous releases still permit recovery of a
recognized draft.

Assembly copies each asset into a file created through the opened draft
directory on POSIX. On Windows, handles hold the staging directories in
place while the file is created. The ownership model separates observing
the draft and creating the child. Its negative control reopens the path and
writes into a replacement. The generated POSIX replays move the real draft
before and after the directory open and check where any bytes were copied.
The assembled `SHA256SUMS` uses the same directory handle and is read back
through the file opened for writing. An interrupted manifest write remains
inside the unpublished assembly directory and is reclaimed on retry. The
manifest replay changes the directory after checksum validation and checks
that the replacement directory receives no manifest.

The checksum pass enumerates, validates SBOMs, and hashes assets through the
draft directory opened for that pass. The model also covers restoring the
original draft after temporarily presenting a different directory at its
path. The replay supplies a replacement with consistent SBOMs and verifies
that the installed manifest describes the original assets.

Recovery enumerates and removes files through the opened draft directory.
Before removing the directory entry it rechecks the identity at its path.
The recovery replay moves the draft at the first file removal and verifies
that the replacement files remain untouched.

The shared [stage cleanup model](release_stage_cleanup.qnt) separates deletion
of the draft, unlinking the marker, and authorizing removal of the stage name.
Both assembly and PyPI recovery bind draft access, the receipt, and marker
unlink to the opened stage. POSIX replays move the stage before opening its
draft and after deleting it. They check that the opened draft is reclaimed
and the replacement is preserved. A separate replay moves the output parent
after a contender occupies the destination. Cleanup removes the unpublished
draft and the caller receives the original collision. Authorization uses the
identity observed before the filesystem removes the stage name. On POSIX the
final identity check and removal resolve that name in the same open parent
directory. On Windows a parent handle denies moving the parent during both
operations. The POSIX replays move the parent immediately before removal and
verify that the replacement retains its directory. The model includes a separate witness
where replacing the name within the checked parent after authorization
changes which empty directory the filesystem removes.

The [stage creation model](release_stage_creation.qnt) begins with the
recorded stage identity. Creation binds the marker and draft to that parent
and confirms the stage name before admitting it. Cleanup in the same attempt
also uses the recorded identity. POSIX replays for assembly and PyPI move the
stage before its directory open, marker creation, and draft creation.

After creation returns, both publishers retain the draft identity for
their `finally` blocks. The next attempt starts with only the on-disk
marker. For a recognized stage with one regular draft directory, Quint
checks both names, two possible identities and three parsed receipts
(original, replacement or empty). An empty marker permits legacy cleanup
at `draft` only. A receipt naming the replacement cannot override the
live claim. A later attempt can reclaim that directory if its receipt
matches. The `lostClaimChangesRecovery` witness records this difference
in authority. The negative control drops the claim during the first
attempt. [Stage creation tests](release_stage_creation_test.qnt).

In [Lean](../HoiminOracle/ReleaseOracle/ReleaseArtifactHandoffModel.lean),
`DraftClaim.losing_claim_changes_decision_iff` gives the exact boundary
for arbitrary identities. The two decisions differ precisely when the
child differs from the live claim and either its receipt matches or the
original name has an empty marker. The marker is the only surviving
identity evidence on restart. This assumes one regular child in the same
stage, with recognized files and no concurrent changes during inspection.

The [generator](../HoiminOracle/ReleaseOracle/Cli/ReleaseArtifactHandoffAuditMain.lean)
crosses both names and both child identities with five marker states.
The [replay](../../tests/test_release_artifact_handoff_oracle.py) interrupts
`release_assembly_draft` and `new_staging_output` before publication, then
enters each context a second time. These 20 `internal-fixture` cases per
publisher compare both outcomes and check that refusal preserves the stage.

| Marker for the sole child | During cleanup | At next entry |
| --- | --- | --- |
| Absent | Unexpected contents | Unexpected contents |
| Truncated before the newline | Invalid marker | Invalid marker |
| Empty at a private name | Missing receipt | Missing receipt |
| Empty at `draft` | Require the live identity | Allow legacy recovery |
| Recorded original or replacement | Require both identities to match the child | Require the receipt to match the child |

Three cases per publisher change from refusal to successful recovery.
All have a replacement directory. Two have an updated receipt, one at
each name. The third uses the empty marker at `draft`. The sensitivity
check drops or retains the claim at the wrong time, admits an empty
private receipt, reverses diagnostic precedence, and treats a truncated
receipt as empty. No case publishes an output.

The [stage parent lease model](release_stage_parent_lease.qnt) checks that
recovery and stage creation operate in the directory whose lock was
acquired. On POSIX both use the open descriptor from the lease. The
replays move the locked parent immediately after acquiring its lease,
before stage inspection, and inside the stage creation call. The
recovery replays hold a separate lease on the replacement and verify
that its active draft survives.

The [stage publication model](release_stage_publication_parents.qnt) starts
after the source name has been checked and tracks the native rename separately
from the result reported by the workflow. On POSIX the rename uses the open
stage and output parent. Moving either parent at the syscall boundary leaves
the replacement draft untouched, and a late destination inside the leased
directory still blocks the move. The model records the case where the
private source name changes inside the open stage after its final check.

The [private draft handoff model](release_private_draft_handoff.qnt) starts
with the original draft name. The first rename moves it to a fresh private
name inside the marked stage. A mismatch never proceeds to publication. The
attempt restores the captured draft only if the old name is free. An
interrupted retry reclaims a private draft only when its receipt matches and
it is the only draft in the stage. The model also includes a replay that
replaces the fresh private name after validation and checks that publication
reports failure even though the final rename took effect.

Recovery can stop before removing the private draft, after removing it,
or after unlinking the marker. The next attempt lists the stage again.
The [private draft tests](release_private_draft_handoff_test.qnt) cover
every combination of vacant and reused names at those three points. A
single new directory with the old receipt fails the identity check.
Two children, or any child without a marker, fail the inventory check
first. The negative control deletes a new occupant on the strength of a
previous check. The shortest failing sequence is capture, interrupt,
reclaim, reuse the private name, then resume without inspecting it.

These transitions model changes **between attempts** in
[`discard_directory_stage`](../../tools/release_staging.py). New occupants
have distinct filesystem identities. The model excludes inode reuse,
changes during a single cleanup attempt, and storage durability after
power loss.

The [Lean model](../HoiminOracle/ReleaseOracle/ReleaseArtifactHandoffModel.lean)
represents each child by its relation to the original receipt. A marked
stage here has a valid receipt. An unmarked stage has no marker file.
The separate private draft admission check covers an empty receipt.
`only_original_or_vacant_can_clear` characterizes all successful inspections.
For an arbitrary finite list of interrupted or completed attempts with no
intervening writer, `refusal_preserves_all_entries` proves that rejection
leaves the entire stage unchanged. The next complete attempt returns
the same verdict and state as a complete attempt at the start of the list
(`further_retries_repeat_the_first_observation`).

The [generator](../HoiminOracle/ReleaseOracle/Cli/ReleaseArtifactHandoffAuditMain.lean) derives
ten `internal-fixture` cases from those cuts. The
[replay](../../tests/test_release_artifact_handoff_oracle.py) calls
`release.discard_assembly_stage` and `pypi_staging.discard_stage` twice
per case. It compares the error category and the presence of the stage,
marker and both children after each call. On refusal it also compares
file bytes and filesystem identities with the snapshot before the first call.

| Interruption | Fixture before retry | Expected effect |
| --- | --- | --- |
| Before draft removal | Approved private child, optionally with a new original name | Clear the sole child. Reject two names before checking identity. |
| After draft removal | Old marker, zero to two new children | Clear a vacant stage. Reject one changed identity or two unexpected names. |
| After marker removal | No marker, zero to two new children | Clear only a vacant stage. |

The fixture interrupts the call that removes the marker immediately
before or after unlinking it. Replacements are allocated while the original
directory still exists. The sensitivity check detects early marker removal,
receipt reuse for another identity, acceptance of unmarked children and
checking identity before the inventory. These checks exercise local
filesystem behavior through internal entry points. The proofs cover
the Lean transitions.

The smoke, attestation, and publication jobs verify the SHA-256 output of the
validation job before extracting its ZIP. They also verify the asset inventory
and embedded checksum manifest after extraction. The
[validated archive model](validated_release_archive.qnt) checks the job
dependencies and rejects a different archive even if its embedded manifest
is consistent. Lean proves that any two accepted reads match the validation
receipt. Five generated cases run the shared verifier and compare its decision
with the result of checking the embedded manifest alone.

Assembly also emits the SHA-256 of the manifest computed in its draft,
after successful installation. Both smoke jobs, attestation, and
publication independently compare their verified manifest with this
assembly output. Lean proves that verification requires both the ZIP
receipt and the assembly manifest. Quint covers a self-consistent
replacement before upload and after unpacking. Eight generated cases
replay all four consumers, including a missing assembly output and a new
build that supplies matching receipts of its own.
[Manifest handoff model](release_manifest_handoff.qnt).

```sh
formal/quint/node_modules/.bin/quint test formal/quint/release_artifact_handoff_test.qnt \
  --main=ReleaseArtifactHandoffTest --backend=typescript --seed=1172
formal/quint/node_modules/.bin/quint test formal/quint/validated_release_archive_test.qnt \
  --main=ValidatedReleaseArchiveTest --backend=typescript --seed=1172
formal/quint/node_modules/.bin/quint test formal/quint/platform_artifact_assembly_test.qnt \
  --main=PlatformArtifactAssemblyTest --backend=typescript --seed=1172
formal/quint/node_modules/.bin/quint test formal/quint/release_assembly_recovery_test.qnt \
  --main=ReleaseAssemblyRecoveryTest --backend=typescript --seed=1172
formal/quint/node_modules/.bin/quint test formal/quint/release_legacy_checksum_test.qnt \
  --main=ReleaseLegacyChecksumTest --backend=typescript --seed=1172
formal/quint/node_modules/.bin/quint run formal/quint/release_assembly_recovery.qnt \
  --main=ReleaseAssemblyRecovery --backend=typescript --seed=1172 --invariant=Safety \
  --max-samples=5000 --max-steps=32 --step=preparedStep --witnesses=failedAfterInstall \
  --witnesses=failedAfterCollision --witnesses=rejectedAfterCleanup
formal/quint/node_modules/.bin/quint test formal/quint/release_manifest_handoff_test.qnt \
  --main=ReleaseManifestHandoffTest --backend=typescript --seed=1172
formal/quint/node_modules/.bin/quint test formal/quint/release_private_draft_handoff_test.qnt \
  --main=ReleasePrivateDraftHandoffTest --backend=typescript --seed=1172
formal/quint/node_modules/.bin/quint test formal/quint/release_stage_creation_test.qnt \
  --main=ReleaseStageCreationTest --backend=typescript --seed=1172
formal/quint/node_modules/.bin/quint run formal/quint/release_stage_creation.qnt \
  --main=ReleaseStageCreation --backend=typescript --seed=1172 --invariant=Safety \
  --max-samples=5000 --max-steps=8 --witnesses=lostClaimChangesRecovery
formal/quint/node_modules/.bin/quint run formal/quint/release_private_draft_handoff.qnt \
  --main=ReleasePrivateDraftHandoff --backend=typescript --seed=1172 --invariant=Safety \
  --max-samples=5000 --max-steps=12 --witnesses=refusedReuse --witnesses=cleaned
(cd formal/HoiminOracle && lake build ReleaseOracle.ReleaseRecoveryProgress)
(cd formal/HoiminOracle && lake exe generate_release_artifact_handoff -- --check corpus/release-artifact-handoff.jsonl)
(cd formal/HoiminOracle && lake exe generate_release_artifact_handoff -- --check-quint ../quint/traces)
(cd formal/HoiminOracle && lake exe generate_release_artifact_handoff -- --check-graph ../quint/release_assembly_recovery_graph.qnt)
(cd formal/HoiminOracle && lake exe generate_release_artifact_handoff -- --check-legacy ../quint/release_legacy_checksum_cases.qnt)
(cd formal/HoiminOracle && lake exe generate_release_artifact_handoff -- --sensitivity)
uv run --frozen --no-sync pytest tests/test_release_artifact_handoff_oracle.py
```

For the optional upstream selector replay, use the same Node 24 installation
and `HOIMIN_ARTIFACT_REPLAY_ROOT` as the
[PyPI downloader replay](#downloading-the-pypi-publication-artifact).

### Release smoke artifact snapshots

The archive and wheel smoke entry points, including a direct call to
`exercise_cli`, require Python assertions to be enabled. They check
this before resolving the artifact or executable path. Startup fixtures
exercise normal mode, `-O`, `-OO`, and equivalent `PYTHONOPTIMIZE`
values. The Quint negative control skips this gate and reaches input
selection with assertions disabled.

The archive and wheel smoke scripts copy their selected package into a private
directory. They check the descriptor returned when opening the package, and
the optional manifest, for a regular file. On POSIX the opens do not wait for
a FIFO writer. Copying the package and reading the manifest each use the
descriptor that was checked. For a release, the scripts verify the manifest
against the digest emitted by assembly and check the copy against its
manifest entry before running any
smoke commands. Archive extraction, the wheel metadata check, `auditwheel`,
`uvx`, and `pip` consume the copy for their respective jobs. The reports
record the digest of that copy.
[Archive smoke](../../tests/archive_smoke.py) ·
[Wheel smoke](../../tests/wheel_smoke.py).

Lean proves that a successful release smoke run requires a matching manifest
and the approved artifact digest. Quint explores file changes before and
after opening each input and between the smoke operations. Its negative cases
cover blocking opens, reading a path again after it changes, and reopening the
wheel between install commands. Ten Lean-generated cases replay the Python
entry points with real package data and substitutes for external commands.
Twelve additional cases exercise input admission against real filesystem entries.
[Lean model](../HoiminOracle/ReleaseOracle/SmokeArtifactModel.lean) ·
[Quint model](smoke_artifact_snapshot.qnt) ·
[Replays](../../tests/test_smoke_artifact_oracle.py).

```sh
formal/quint/node_modules/.bin/quint test formal/quint/smoke_artifact_snapshot_test.qnt \
  --main=SmokeArtifactSnapshotTest --backend=typescript --seed=1172
(cd formal/HoiminOracle && lake exe generate_smoke_artifact -- --check corpus/smoke-artifact.jsonl)
(cd formal/HoiminOracle && lake exe generate_smoke_artifact -- --sensitivity)
uv run --frozen --no-sync pytest tests/test_smoke_artifact_oracle.py
```

### Smoke manifest scans

Release smoke reads the opened `SHA256SUMS` in chunks of at most 64 KiB. It
feeds every byte to SHA-256 and carries the match for the exact artifact row
across reads. CR and LF end a row. EOF can end the final row without a
delimiter. The verifier requires the approved manifest digest even after it
has found the row, and reports a digest mismatch before a missing row.

Lean proves equivalence with exact membership in the delimited records and
proves that a second delimiter cannot add a nonempty record. Eighteen
generated byte fixtures replay the Python scanner and compare the actual
SHA-256. Quint tracks the full byte input to the hash. Its negative cases
read the entire manifest at once, drop a partial row at a chunk boundary,
stop hashing after finding a row, or accept a row despite a changed suffix.
[Lean model](../HoiminOracle/ReleaseOracle/SmokeManifestModel.lean) ·
[Quint model](smoke_manifest_scan.qnt) ·
[Replays](../../tests/test_smoke_artifact_oracle.py).

### Smoke archive executable extraction

The archive smoke checks the member names and types before copying the selected
executable. It reads the member in chunks of at most 64 KiB into a private file.
An empty member or a failed copy leaves no executable at the final path. After
the copy reaches EOF and closes successfully, the smoke sets the mode and moves
the file into a newly created destination. It streams the published file to
compute the binary SHA-256 in the report.

Lean proves that the copy reads within its chunk bound and publishes the exact,
nonempty input bytes only after a successful copy. Fourteen generated cases
exercise ZIP and tar.gz with the real extractor. Quint checks visibility before
EOF, read and write errors, a destination collision, and a failed rename. The
negative cases read the entire member at once or publish a partial executable.
[Lean model](../HoiminOracle/ReleaseOracle/SmokeArtifactModel.lean) ·
[Quint model](smoke_archive_extract.qnt) ·
[Replays](../../tests/test_smoke_artifact_oracle.py).

### Smoke report byte equality and exit codes

The mutation command and native report readback capture stdout and stderr with
a separate 256 MiB limit on each stream. A chunk must fit before the runner
retains it. Overflow closes the subprocess transport, and a successful
capture waits for the child to exit and both pipes to close. The mutation
command's saved report must decode from one complete Zstandard frame to
exactly the captured stdout bytes. The smoke test then decodes UTF-8 and splits
JSONL records at CR and LF. Unicode separators inside JSON strings, such as
filenames containing U+2028, stay in the record. Only empty records and
records consisting of ASCII spaces and tabs can be skipped. Their bytes
still participate in the comparison of stdout and the saved frame.
A record containing a bare `NaN`, `Infinity`, or `-Infinity` fails JSON
decoding, even in an opaque configuration field. Quoted spellings and
valid exponent notation continue through the ordinary JSON decoder.
[JSON number grammar](https://www.rfc-editor.org/rfc/rfc8259.html#section-6).

Fields used to decide whether the run succeeded must occur at most once
in their containing object. The check uses decoded names, so escaping a
letter does not distinguish two spellings of the same name. It also
checks later mutants after finding a conclusive outcome. Opaque
configuration objects can contain repeated member names.

An object representing a mutant outcome must carry exactly one tag,
`executed` or `reused`. A termination object carries only `Exit`.
Multiple tags in either object cause rejection even when one tag and its
payload would establish a conclusive result on their own.

A successful summary requires the JSON integer `0`. An executed mutant
contributes a conclusive result only if its output is complete and its
exit code is a signed 32-bit integer. The JSON token `-0` is treated as
floating-point, as in the Rust reader.
[Smoke implementation](../../tests/wheel_smoke.py).

Each executed outcome carries an output reference and elapsed time.
The output token is a string, and its byte counts and elapsed seconds
are unsigned 64-bit integers. Elapsed nanoseconds are unsigned integers
below one billion. The smoke check validates the payload on every
mutant, including those that follow a conclusive result.

Each mutant's reported status must agree with its outcome. The final
summary must match the counts derived from those outcomes. The score
is the killed count divided by the total killed and survived count.
A completed run contains zero inconclusive mutants.

The event stream uses the published schema version and one run ID.
Unsigned 64-bit event sequences strictly increase and may contain gaps.
The run has one header, one baseline before mutant starts, and a final
summary. Each mutant finishes once with the same ID and mutant sequence
as its start. All starts must have a matching finish before the summary.

The baseline must exit with the integer code zero. Its output reference
has the same named fields and unsigned counts as a mutant output
reference. Its elapsed milliseconds fit in an unsigned 64-bit integer.
The header records a string resource-control mechanism. The header,
baseline, and each finished mutant record either `hard` or `best_effort`
as their resource mode. Each event supplies its own mode.

Lean proves that, given a complete run and a decoded frame, acceptance
requires exact byte equality. Lean also proves the accepted exit-code forms
and the integer bounds, and proves that blank filtering retains a record
containing any character other than space or tab. Its value-token model
checks for bare constants anywhere among the tokens and distinguishes
their quoted forms. Lean proves that repeating a checked name in one
object causes rejection and that inserting an unchecked name preserves
the result. It also proves that selecting a tagged variant requires a
singleton object. Lean also proves that execution evidence requires
both objects and that integer members obey their exact bounds. The
Lean JSON parser checks the rendered fixtures and decodes the member
names. The report sequence model proves that the reported status agrees
with the outcome and that the conclusive and inconclusive counts
partition the results. Its archive model requires a preceding baseline
before a mutant starts and rejects a repeated baseline. Lean proves that
an accepted baseline reports an `Exit` object with integer zero and
that a resource mode must be one of the two published strings.
Quint checks representative records, line endings, and values near the
integer bounds. Its variants reproduce the CRLF byte mismatch, Unicode
record splitting, general whitespace filtering, acceptance of bare
constants, acceptance of numeric values with the wrong JSON type or
range, keeping the last duplicate field, and partial matching of
tagged objects, ignoring execution evidence, ignoring the reported
status or summary counts, ignoring event order or identity, and ignoring
baseline or resource evidence. The 291 Lean-generated cases cover
capture limits, report readback, and diagnostic previews.
[Lean model](../HoiminOracle/ReleaseOracle/SmokeReportWireModel.lean) ·
[Lean report sequence model](../HoiminOracle/HoiminOracle/ReportSequenceModel.lean) ·
[Quint model](smoke_report_wire.qnt) ·
[Subprocess replay](../../tests/test_smoke_report_wire_oracle.py).

Lean proves that each captured stream stays within its limit and that
later chunks leave an overflowed capture unchanged. Quint explores
interleaved pipe reads, process exit, pipe closure, and timeout.
Its negative controls retain bytes beyond the limit or accept process
exit before both pipes close. [Quint capture model](smoke_report_capture.qnt).

Command failures and invalid report fields use diagnostic previews.
Rendering takes up to 4,096 input bytes or characters, split between the
beginning and end when the value is longer, and reports the omitted and
total counts. The runner slices the input before escaping it. A malformed
JSON object or array in a scalar field is described by its size. Lean
proves that the preview and omitted counts account for the entire input.
Quint checks that rendering occurs after rejection and obeys its own budget.

The smoke runner opens the saved report without waiting for a FIFO
writer on POSIX and requires a regular file on the resulting descriptor.
A symbolic link to a regular file is admitted. The runner copies
the bounded compressed stream from that descriptor into a private file
as it checks the decoded bytes against stdout. It passes that
file twice to the installed CLI's `progress` command, which requires two
inputs. Acceptance requires a successful command and two usable input
entries for that file. This exercises the native report reader, including
its stable candidate ID checks.

`SmokeReportReadback` models opening the file, byte comparison,
replacement of the producer's path, and the native reader's observed
result. Repeating the private path preserves the same input for both
reads. The Lean fixtures cover FIFO refusal, replacement after open,
malformed results, and unusable entries. The Quint negative controls
use a blocking open, reopen the producer path, or skip native validation.
[Quint model](smoke_report_readback.qnt).

```sh
formal/quint/node_modules/.bin/quint test formal/quint/smoke_report_wire_test.qnt \
  --main=SmokeReportWireTest --backend=typescript --seed=1172
(cd formal/HoiminOracle && lake exe generate_smoke_report_wire -- --check corpus/smoke-report-wire.jsonl)
(cd formal/HoiminOracle && lake exe generate_smoke_report_wire -- --sensitivity)
uv run --frozen --no-sync pytest tests/test_smoke_report_wire_oracle.py
```

### GitHub Release draft publication

`GitHubReleasePublication` follows a reserved tag through release lookup,
draft creation and confirmation, transfer planning, uploads, remote digest
verification, and the publish request. The model assumes serial publishing
for the tag and allows transfers to finish in any order. The paginated list
after transfer and the final draft response are separate observations and
can disagree. Quint uses three representative assets, while Lean accepts
an arbitrary number. [Release workflow](../../.github/workflows/release.yml).

The job reads all pages of the GitHub release inventory. A single record for
the exact tag supplies both the release ID and its draft status. An
unavailable or ambiguous inventory stops the job before any write. A
successful inventory without that tag permits one create request. The
job reads the inventory again after the request, including after errors.
An observed draft can proceed even if the create response was lost.
[GitHub release inventory](https://docs.github.com/en/rest/releases/releases#list-releases).

The job keeps the exact manifest produced by local verification outside the
upload directory. It compares the draft's asset listing with that manifest,
including the manifest's own digest, before selecting uploads. Only missing
files and files with an incomplete state or a different digest are selected.
Files outside the manifest stay outside the upload list. Each listed row,
including these files, must carry a positive integer asset ID that appears
once across all pages. An invalid or unavailable listing blocks all uploads.
A matching draft skips the uploads.
[GitHub release asset listing](https://docs.github.com/en/rest/releases/assets#list-release-assets) ·
[Draft check](../../tools/release_draft.py).

For a selected name that already exists, the workflow rereads the draft
before deleting anything. It uses the planned asset ID only if the latest
response still shows that ID under the required name with a mismatch. It
keeps a now-verified asset and uploads without deletion if the name is absent.
It stops on a different mismatching ID or malformed asset rows. The
[replacement model](release_asset_replacement.qnt) exercises these decisions
and shows how a rename after the last read can still race with the DELETE.
Lean proves that a deletion requires a matching name and ID on a
nonmatching observed row. Eight generated cases replay the replacement
decisions through the actual workflow.
[GitHub release asset API](https://docs.github.com/en/rest/releases/assets#update-a-release-asset).

When a delete request reports an error, the workflow rereads the draft
before deciding whether to upload. A confirmed missing name allows upload.
A matching asset is retained. A still-present nonmatching asset is checked
again with the rest of the inventory at the end of the batch. Lean proves
that an upload after a failed delete reply requires a valid observation that
the target name is absent. Quint explores a delete that applied before its
reply was lost, a refusal, and changes between the request and the recovery
read. Eight generated cases replay the recovery decisions through the
actual workflow.

The upload URL contains the same release ID used to read the draft. The
[upload identity model](release_upload_identity.qnt) checks that a reassigned
tag cannot redirect those uploads to another release. A rejected replacement
can leave a missing or `starter` asset, and a lost reply can
leave a complete asset. Following any upload attempt, the job checks the entire
draft listing. Each required name must appear once in the uploaded state with
the expected SHA-256 digest. A failed upload can still lead to publication if
that check confirms all files. After the publish request, the job reads the
release by ID and checks the returned ID, tag, `draft: false`,
`prerelease: false`, and the digest of each required asset in that response.
It then verifies the paginated asset listing. Both reads enforce the same
asset ID rule, so two rows with different names cannot confirm two assets
through one ID. It performs these reads after both acknowledged and lost
replies and when a rerun finds an already published release. Only successful
confirmation and a fresh matching Git tag
read produce the manifest digest for automatic PyPI publication. The request retains
`make_latest=legacy`, so GitHub selects Latest across tags.
[GitHub CLI upload](https://cli.github.com/manual/gh_release_upload) ·
[GitHub release API](https://docs.github.com/en/rest/releases/releases#get-a-release).

Before each deletion, upload, or publish request, the job checks the
selected release's ID, tag, draft status, and `prerelease: false` in a fresh
response. It then resolves the Git tag to the expected build commit. Draft
creation and final confirmation of a published release also require a fresh
matching tag read. In the final draft response, the job checks the
embedded asset list against the verified manifest. It requires every
expected asset to appear once, in the uploaded state, with the correct
SHA-256 digest and a distinct asset ID. An earlier paginated inventory cannot
authorize publication when the final response lacks the required evidence.
The [draft write model](github_draft_write_guard.qnt) checks transitions
within and between two assets, plus draft creation and confirmation. It
allows the draft metadata and Git tag to change independently between
requests. Lean proves that a plan of any length sends only the prefix
supported by matching draft and Git tag observations. Generated cases
replay the workflow and compare its reads and writes, including a tag
moving after deletion, before the publish request, or before confirmation.
[Git references](https://docs.github.com/en/rest/git/refs#get-a-reference).

Lean proves that an identified release uses one matching row, a rerun requires
a matching published response, success requires all required assets to be
verified, and draft repair preserves matching files. The asset-row proof
requires a verified row for every expected filename and a positive, distinct
ID for every observed row. Quint detects mutations that assume absence
after a failed lookup, bypass draft creation confirmation,
overwrite verified draft assets, bypass the digest checks, or trust an
acknowledged publish request without reading the published assets. It also
detects a rerun that accepts matching assets without confirming the release
identity, a prerelease accepted in place of a full release, and a publish
request sent after the final draft response reports a changed digest. A
matching paginated listing can hide a changed digest in the published release
response when the embedded assets are ignored. The sixty-one publication cases
run the actual verification CLI and publish
shell against a local `gh` double.
They compare command order, exit status, and server state, including lost
replies, a published release with a different manifest, and unavailable or
mismatching confirmation reads. Four more generated cases compare writing
to the originally selected ID with looking up the tag again. [Lean model](../HoiminOracle/ReleaseOracle/GitHubReleasePublicationModel.lean) ·
[Workflow replay](../../tests/test_release.py).

```sh
formal/quint/node_modules/.bin/quint test formal/quint/github_release_publication_test.qnt \
  --main=GitHubReleasePublicationTest --backend=typescript --seed=1172
formal/quint/node_modules/.bin/quint test formal/quint/release_upload_identity_test.qnt \
  --main=ReleaseUploadIdentityTest --backend=typescript --seed=1172
formal/quint/node_modules/.bin/quint test formal/quint/github_draft_write_guard_test.qnt \
  --main=GitHubDraftWriteGuardTest --backend=typescript --seed=1172
formal/quint/node_modules/.bin/quint test formal/quint/release_asset_replacement_test.qnt \
  --main=ReleaseAssetReplacementTest --backend=typescript --seed=1172
(cd formal/HoiminOracle && lake exe generate_github_release_publication -- --check corpus/github-release-publication.jsonl)
(cd formal/HoiminOracle && lake exe generate_github_release_publication -- --sensitivity)
uv run --frozen --no-sync pytest tests/test_release.py -k 'draft_publication_model or release_asset_upload_target or draft_asset_check or release_draft_guard or rechecked_asset_replacement or release_delete_recovery'
```

### Release and PyPI file admission

`ReleaseAdmission` models the checks before SBOM and manifest validation.
Release assembly accepts stable and `-dev.N` versions, maps preview versions
to `.devN` for wheel matching, and requires one compatible wheel per platform.
It then compares the whole directory inventory, excluding `SHA256SUMS`.
PyPI preparation requires a stable `v` tag, the same tag in the decoded
release object, and Boolean `false` for both draft and prerelease. The wheel
names must use the stable workflow's exact interpreter, ABI, and platform tags.
[Release naming policy](../../tools/release_policy.py), [PyPI admission](../../tools/pypi_release.py).

The [Lean model](../HoiminOracle/ReleaseOracle/ReleaseAdmissionModel.lean)
proves the inventory and per-platform count requirements. For valid stable
metadata and unchanged wheel names, a build that passes the publication
check also passes PyPI admission.
The Quint model preserves the order of those checks and the first platform
whose count fails in assembly. Its negative control accepts a false-like
value as a published-release flag.

The 36 generated cases replay the actual Python checks on local inventories.
Preview and stable builds must match the PyPI platform inventory before
installing the assembly. Stable signing checks the inventory again. A single
Linux wheel can list `manylinux2014_x86_64` and `manylinux_2_17_x86_64` in
either order. Supplying both filenames or repeating a tag fails admission.
The cases include compatibility aliases, preview versions, multiple failures,
and uppercase `.WHL` discovery through the platform's normal glob rules.
The Lean metadata model takes a decoded object. Raw duplicate-key fixtures
also exercise the Python parser's use of the final value. The replay records
the wheel-to-SBOM pairings in assembly and stops at the manifest read in the
PyPI job. [Python JSON decoding](https://docs.python.org/3.14/library/json.html#repeated-names-within-an-object), [Python glob casing](https://docs.python.org/3.14/library/pathlib.html#pathlib.Path.glob).

```sh
formal/quint/node_modules/.bin/quint test formal/quint/release_admission_test.qnt \
  --main=ReleaseAdmissionTest --backend=typescript --seed=1172
(cd formal/HoiminOracle && lake exe generate_release_admission -- --check corpus/release-admission.jsonl)
(cd formal/HoiminOracle && lake exe generate_release_admission -- --sensitivity)
uv run --frozen --no-sync pytest tests/test_release_admission_oracle.py
```

### SBOM dependency graph

`SbomGraph` separates component reference uniqueness from the dependency-node
set. The uniqueness check includes all nested components. The graph rows and
their edge targets must refer to the root or a direct component. The graph
check precedes the version checks for workspace members and the vendored Ruff
identity check. [SBOM validator](../../tools/sbom.py).

The [Lean model](../HoiminOracle/ReleaseOracle/SbomGraphModel.lean) follows the
validator's LIFO traversal. A vertex is expanded on its first pop. The proof
bounds the total number of pops by one plus the number of edge occurrences
and proves that the visited set equals reachability from the root. A reachable
cycle therefore passes the traversal, while a disconnected cycle leaves
unvisited vertices. Quint checks the explicit traversal against repeated
successor expansion and detects a negative control that rejects a repeated pop.

The 26 generated cases replay both the dependency-graph validation and the
release checksum entry point. The replay exercises nested reference collisions,
edge and node errors, reachable and unreachable cycles, and member and vendor
checks. It checks that rejected releases preserve their previous manifest.
The Lean model consumes structured component fields and a flattened list of
nested references. The full replay also runs the CycloneDX schema and checks
vendor properties through the production code.

```sh
formal/quint/node_modules/.bin/quint test formal/quint/sbom_graph_test.qnt \
  --main=SbomGraphTest --backend=typescript --seed=1172
(cd formal/HoiminOracle && lake exe generate_sbom_graph -- --check corpus/sbom-graph.jsonl)
(cd formal/HoiminOracle && lake exe generate_sbom_graph -- --sensitivity)
uv run --frozen --no-sync pytest tests/test_sbom_graph_oracle.py
```

### Release version writes

`set-version` acquires a checkout lock before reading the two manifests and
two lockfiles. It updates six version fields in the parsed TOML, including the
three workspace packages in `Cargo.lock`. Cargo
uses `-dev.N` and Python uses `.devN` for development releases. All four
files are staged on the checkout filesystem and checked byte-for-byte before
installation. The updater replaces `Cargo.toml`, `pyproject.toml`,
`Cargo.lock`, and `uv.lock` in that order. The pathname used for locking is
separate from those files. A single staging directory is reserved for the
checkout. After validating the TOML and while holding the lock, a retry
discards the earlier drafts from the marked directory and stages fresh copies.
An empty directory left before marking or after removing the marker can be
claimed again. The updater refuses an occupied directory without an ownership
marker, unexpected entries, and linked drafts. [Implementation](../../tools/release_version.py).

`ReleaseVersionTransaction` checks admission, metadata rejection, staging
failure, prefix installation, and retry with one or two requests. It covers
exit while claiming, writing, installing, and clearing the staging directory.
One negative control lets a competing writer bypass the lock and alter a pathname
owned by the first request. A second negative control skips removing the
staging directory on success. The [Lean model](../HoiminOracle/ReleaseOracle/ReleaseVersionWriteModel.lean)
proves that semantic edits preserve examples and are idempotent, that
retrying any prefix recovers the complete update when each file edit is
idempotent, and that a competing request cannot change a locked prefix. The
namespace model requires an empty owned stage after a partial cleanup retry.

The production replay checks failure immediately before or after each
replacement and process exit before installation or after each replacement.
It compares the resulting files and retries with Lean-generated expectations.
A second exit during the removal of stale drafts leaves the installed prefix
intact. The next invocation can use a different version and removes the
staging directory on success.
A cross-process replay stops the first call after it replaces `Cargo.toml`,
checks that a second request reports contention, and retries the second
request after the first completes. Additional replays check malformed or
ambiguous TOML, a truncated staged `Cargo.lock`, multiline examples, and
initially hard-linked paths.

`ReleaseVersionText` checks line endings at the read, staging, and replacement
boundaries for one file across two requests. The model varies LF and CRLF by
line and permits an unterminated final line. Its negative control translates
CRLF during the read. The production reader passes UTF-8 text to the parser
with its terminators intact. The Lean text model takes the selected version
tokens as input and proves that an edit preserves terminators and unbound
lines, and that a second edit with the same request preserves the serialized
result. Three generated cases compare all four installed files byte-for-byte.
They cover version-looking text inside multiline literals, comments and
unrelated lock entries, including an interruption after two replacements.

Each replacement installs a complete file. Readers may observe a prefix of
the new versions after an interrupted invocation or during installation.
The model assumes cooperating writers, regular version files, and a
filesystem that supports native locks and atomic replacement. It covers
process exit and reported write errors with stable inputs between attempts.
An already corrupted lockfile that remains valid TOML can still require
separate dependency resolution.

`ReleaseVersionWrite` and `ReleaseVersionIdentity` retain the historical
direct writer as negative evidence. Their separate model and sensitivity
checks preserve the counterexamples for regex matching, shared file
identities, truncated writes, and overlapping calls.

```sh
formal/quint/node_modules/.bin/quint test formal/quint/release_version_transaction_test.qnt \
  --main=ReleaseVersionTransactionTest --backend=typescript --seed=1172
formal/quint/node_modules/.bin/quint test formal/quint/release_version_text_test.qnt \
  --main=ReleaseVersionTextTest --backend=typescript --seed=1172
(cd formal/HoiminOracle && lake exe generate_release_version_write -- --check corpus/release-version-write.jsonl)
(cd formal/HoiminOracle && lake exe generate_release_version_write -- --sensitivity)
uv run --frozen --no-sync pytest tests/test_release_version_write_oracle.py
```

### Standalone release packaging

`package` reads the size and SHA-256 of each input, then writes a private
candidate on the destination filesystem. It checks the member names in order
and matches each uncompressed fingerprint before replacing the output. The
TAR check also reads through the gzip trailer and requires a regular
executable with mode `0755`. [Implementation](../../tools/release_archive.py).

`ReleaseArchiveInstallation` checks write, verification, replacement, and
retry. A size-only negative control accepts an equal-size edit and violates
the invariant that an installed candidate carries the approved bytes. Lean
proves that publication requires approval and successful replacement and
that a reported preparation, verification, or replacement failure leaves
the previous archive intact. The model treats digests as observations of
the bytes read, with a baseline obtained one input at a time.

`ReleasePackage` models the checks before opening the archive, the five
members written in order, and the close outcome. The [Lean model](../HoiminOracle/ReleaseOracle/ReleasePackageModel.lean)
proves that a successful call produces the complete ordered inventory, that
members retained after a source error form a prefix of the inventory, and
that an error before opening preserves any earlier output. A retry that opens
the destination writes a new archive there. [Package implementation](../../tools/release.py#L238).

ZIP closes when a member read fails and retains the completed entry records.
The tar context leaves out the end-of-archive blocks after a member error.
The gzip stream still closes on a tar member error. A late gzip close error
can replace the reported member error. Given a directory as input, ZIP
emits a directory entry and the tar path fails when it opens that input. ZIP
follows symbolic links to files. TAR stores those links as symbolic link
entries and sets the executable entry's TAR header mode to `0755`.

When several regular-file inputs share an identity, TAR stores the data
under the first name in archive order and writes hard-link entries for
later names. ZIP stores data under each name. Lean proves that every modeled
TAR hard link references an earlier data entry for the same file identity,
and that relabeling the file identities preserves the archive body.

If a read fails with input data still unread after its archive entry opens,
ZIP closes the entry and records the copied size in the local header and
central directory for the seekable archive output.
TAR leaves the original size in its header and retains the copied data
without end blocks. Lean proves that an interrupted entry immediately
follows the completed prefix and that its recorded size equals the bytes
written for ZIP and exceeds them for TAR. A TAR hard-link entry needs no
payload read, so a fault that only affects reading its data cannot stop it.

If EOF arrives before the original file size, ZIP stores the bytes returned
and continues writing later entries. TAR requires each read to return the
requested amount and reports an error after a short read. Lean proves that
the modeled TAR retains the complete 16 KiB chunks that precede premature
EOF. ZIP checks for EOF after it has copied all the data, including for an
empty file. An error on that read stops packaging with a readable ZIP entry
containing the full payload. TAR stops reading at the size in the header.

If the input grows after the archive library samples its size and before it
reads from the opened stream, ZIP copies through EOF and TAR copies the sampled
size. Lean proves the two byte counts, including when the sampled size is
zero. A TAR hard link still refers to the data already written under the
earlier name, even if the file grows when the packager opens the later name.

The 71 generated cases exercise the archive writer used for the private candidate and decode its outputs.
They compare member order, payloads, modes, TAR end blocks, retry results,
and the bytes left after failures. Read errors before EOF are injected at
chunk boundaries. The premature-EOF and growth fixtures check the sampled size
at the archive metadata call, then truncate or extend the real input before
the payload read. The archive libraries read from the resulting files with their
ordinary streams. For a file sampled at 48,000 bytes and truncated to 32,771,
ZIP stores all 32,771 bytes and continues. TAR reports a read failure and
leaves 32,768 payload bytes in the incomplete archive.
Close faults are injected after the library finishes writing the archive
or closing the gzip stream.
Shared identities represent distinct hard-linked paths with a stable device,
a nonzero inode, and a link count greater than one during an attempt.

The historical checksum replay sends two archives straight from the writer
to checksum assembly. Those ZIPs contain a shortened or empty notice.
The manifest binds the resulting archive bytes, and extracting the
unchanged executable succeeds. The production packager rejects those
candidates before creating or replacing the release archive.

The production replays cover short and growing ZIP members and late ZIP,
TAR, and gzip close errors. Each error preserves the prior archive and
removes the private candidate. The same-size edit replays replace the
notice between the baseline and archive read, and both formats reject the
changed candidate. A clean retry reads the current sources and installs a
complete archive. The TAR growth case can retain the previously sampled
prefix because those are the bytes in the baseline. Replacement checks
assume an ordinary process-level filesystem rename.

The archive writer uses a marked stage reserved for the output name, under
the same artifact-directory lock as checksum assembly. It creates the
candidate exclusively and opens archive payload sources and the candidate
for verification as regular files. On POSIX a FIFO encountered at either
open is refused without waiting. Regular member metadata and data come
from the same descriptor. TAR stores symbolic-link metadata from the
pathname. Eight generated cases exercise FIFO access, substitution after
the source is open, a linked candidate name, and retry across both formats.
The installation model assumes exclusive use of the stage between verification
and replacement.
If the process exits,
rebuilding the same archive removes its abandoned draft before writing a new
one. The process-exit replays stop before and after replacement, then rebuild
the archive and regenerate the checksums against the complete inventory.

```sh
formal/quint/node_modules/.bin/quint test formal/quint/release_archive_installation_test.qnt \
  --main=ReleaseArchiveInstallationTest --backend=typescript --seed=1172
(cd formal/HoiminOracle && lake exe generate_release_package -- --check corpus/release-package.jsonl)
(cd formal/HoiminOracle && lake exe generate_release_package -- --sensitivity)
uv run --frozen --no-sync pytest tests/test_release_package_oracle.py
```

### Wheel staging after standalone packaging

After the standalone archive returns successfully, the `package` CLI copies
each direct `target/wheels/*.whl` match into a private directory on the
destination filesystem. It records the source length and SHA-256 before the
copy and compares them with the staged file before replacing the wheel in
`dist`. Both source opens and the draft readback check the opened
descriptor. On POSIX these opens refuse a FIFO without waiting for a writer.
The transfer creates its draft exclusively, so an occupied name cannot cause
an existing file or a hard link to be truncated. A transfer error, a content
mismatch, or a replacement error preserves the prior destination and stops
the command. Earlier completed copies remain visible.
[CLI implementation](../../tools/release.py).

Lean proves that each completed wheel contains the source bytes observed
before the copy and that every other destination retains its prior contents.
Its retry theorem
also covers an archive failure before wheel staging, which preserves the
previous archive and all wheel destinations. The caller assembles
the archive again and scans the current wheel inputs from the start. Files
whose names are absent from that scan retain their previous bytes.
[Lean model](../HoiminOracle/ReleaseOracle/ReleaseWheelStageModel.lean).

In Lean, `afterArchive` gates both the direct-copy control and the verified
transfer. In [Quint](release_wheel_stage.qnt), `startAttempt` snapshots the
published files and clears the scan position. `archiveSafety` checks when
scanning can start, `orderSafety` checks the attempted prefix and
`publicationSafety` checks the resulting files. It derives the allowed error
from the fault and prior destination independently of the staging action.

Quint tracks copy order, interruption before the first byte and after the
last byte, and reuse or rejection on retry. The negative controls copy
directly or trust a successful transfer of different bytes. The 38 generated cases
exercise the real `package` CLI and compare archive states, destination
bytes, and retries. The replay fixes glob order and injects errors into
real file transfers. In two cases it changes the source immediately before
the copy, first to a shorter sequence and then to different bytes of the same
length. The model treats wheel contents as opaque bytes, with digest equality
representing byte equality, and assumes separate source, archive, and wheel
destinations. [Replay](../../tests/test_release_wheel_stage_oracle.py).

The [wheel open model](release_wheel_file_open.qnt) tracks the source before
and after opening, the draft name, and any peer file linked at that name.
Its negative controls block while opening a FIFO or overwrite the linked
file. Lean proves that the guarded transfer returns, preserves peer bytes,
and publishes the approved wheel bytes or preserves the prior wheel. Four
generated filesystem cases reject a substituted FIFO or linked draft and
then retry with a fresh wheel. The model assumes exclusive use of the stage
between draft verification and replacement.

An end-to-end fixture interrupts the transfer of a valid wheel and then
retries with an empty selection. The platform SBOM command finds no wheel
and refuses to write its report. Other fixtures pass staged outputs and
companion reports to checksum assembly. They cover duplicate and stale
wheel names, an occupied wheel directory, and successful repair.
[Lean composition](../HoiminOracle/ReleaseOracle/ReleaseStagedAssemblyModel.lean).

The wheel loop reuses one marked stage under the artifact-directory lock.
After a successful archive build, a retry reclaims the owned draft before
enumerating the wheels, including when the retry has no matches. The
[Quint recovery model](release_wheel_recovery.qnt) detects a retry that skips
cleanup when a wheel disappears. Lean proves that a process exit before
replacement preserves the prior public wheel and that a successful retry
publishes the new input bytes or preserves the public wheel if it is unlisted.
Six Lean-generated subprocess cases stop during a copy or on either side of
replacement. The replay checks the public wheel, the stage, and checksum
assembly after a fresh invocation of `package`.

```sh
formal/quint/node_modules/.bin/quint test formal/quint/release_wheel_stage_test.qnt \
  --main=ReleaseWheelStageTest --backend=typescript --seed=1172
formal/quint/node_modules/.bin/quint test formal/quint/release_wheel_recovery_test.qnt \
  --main=ReleaseWheelRecoveryTest --backend=typescript --seed=1172
(cd formal/HoiminOracle && lake exe generate_release_wheel_stage -- --check corpus/release-wheel-stage.jsonl)
(cd formal/HoiminOracle && lake exe generate_release_wheel_stage -- --check-recovery corpus/release-wheel-recovery.jsonl)
(cd formal/HoiminOracle && lake exe generate_release_wheel_stage -- --sensitivity)
uv run --frozen --no-sync pytest tests/test_release_wheel_stage_oracle.py
uv run --frozen --no-sync pytest tests/test_release_wheel_stage_oracle.py \
  -k staged_wheel_copy_installs
```

### SBOM capture

`SbomCapture` models output admission, removal of legacy workspace sidecars,
command outcomes, validation of the isolated lock, and publication by
replacement. The [Lean model](../HoiminOracle/ReleaseOracle/SbomCaptureModel.lean)
proves that aliases of managed files are refused before cleanup and that a
successful capture keeps the original lock and removes the legacy sidecars.
A command or parse error is reported even if the generator changed the copy
of the lock.

Release jobs supply `target/sbom` paths. Capture writes and checks a draft in
a marked directory beside the output. An error or process exit before
replacement preserves the previous output or its absence. An exit after
replacement leaves the complete capture installed. The next capture can clear
the recognized draft and publish fresh output. Six Lean-generated replays
terminate the real capture subprocess with both absent and previous outputs.
The models assume a running host and ordinary filesystem replacement.
[Capture implementation](../../tools/capture_sbom.py).

Each attempt copies the Cargo manifests, lockfile, workspace members, vendored
dependencies, and Cargo config into a fresh temporary directory. The generator
writes there and the capture maps package references back to the checkout URI.
The [workspace model](sbom_workspace.qnt) checks that a Cargo child surviving
its capture driver cannot change the checkout or a later capture. Two
Lean-generated subprocess replays let the old child write before or after the
retry publishes. A hard exit can leave the old temporary directory for
system cleanup.

Current capture and version stamping can still recover the marked
`Cargo.lock` snapshot left by an older capture. The [lock recovery model](sbom_lock_recovery.qnt)
covers the old snapshot and atomic restoration protocol. Lean proves recovery
retires the modeled snapshots before a version update. Seven subprocess replays
recreate the old layouts and use the current entry points for recovery. This
compatibility path assumes the older process and its Cargo writer have stopped.

The [checkout lease model](sbom_checkout_lease.qnt) checks coordination
between capture and release version updates. Capture holds the checkout
lease through snapshot, generation, and publication. A second capture waits,
and version stamping reports contention and can retry after release.

```sh
formal/quint/node_modules/.bin/quint test formal/quint/sbom_capture_test.qnt \
  --main=SbomCaptureTest --backend=typescript --seed=1172
formal/quint/node_modules/.bin/quint test formal/quint/sbom_checkout_lease_test.qnt \
  --main=SbomCheckoutLeaseTest --backend=typescript --seed=1172
formal/quint/node_modules/.bin/quint test formal/quint/sbom_lock_recovery_test.qnt \
  --main=SbomLockRecoveryTest --backend=typescript --seed=1172
formal/quint/node_modules/.bin/quint test formal/quint/sbom_workspace_test.qnt \
  --main=SbomWorkspaceTest --backend=typescript --seed=1172
(cd formal/HoiminOracle && lake exe generate_sbom_capture -- --check corpus/sbom-capture.jsonl)
(cd formal/HoiminOracle && lake exe generate_sbom_capture -- --sensitivity)
uv run --frozen --no-sync pytest tests/test_sbom_capture_oracle.py
```

### SBOM finalization

`sbom.finalize` reserves a marked stage on the output filesystem for each
report and asset name pair. Calls with the same pair acquire a shared lock
before reclaiming the stage. Calls with different pairs can validate and
replace concurrently, even if they target the same report path. The last
successful replacement determines which document remains there. In the former
shared-path implementation, a controlled overlap let A validate A's document
and move B's document. B then failed with `FileNotFoundError`.
[SBOM finalization](../../tools/sbom.py).

Quint tracks the document each caller validates and moves under both layouts.
Lean proves that for private paths, every operation preserves the other
caller's candidate and every successful caller moves the document it validated.
The finite model covers two callers after capture verification. Each operation
is a scheduler step, and each private path remains under its caller's control.
[Lean model](../HoiminOracle/ReleaseOracle/SbomFinalizeModel.lean).

The Python replay runs 15 private-path schedules through the actual finalizer.
It observes the document validated and moved, each caller's result, and the
bytes remaining at the candidate and final paths. The new schedules cover a
refused replacement while the other caller holds a validated candidate and a
cleanup failure after the other caller has already published. The corpus also
retains the historical shared-path schedules. [Replay](../../tests/test_sbom_finalize_oracle.py).

The [Quint recovery model](sbom_finalize_recovery.qnt) checks ownership across
same-pair claims, independent stages, and recovery after an exit. Its negative
control reclaims a live writer's stage. Lean proves that reclaiming a slot
leaves the other slot untouched, a live or unowned slot refuses recovery, and
a successful retry publishes freshly validated bytes and removes its stage.
Three Lean-generated cases terminate a real finalizer during a partial write
or on either side of replacement. They check the visible report and stage
before retrying the same name pair and regenerating `SHA256SUMS`. A separate
subprocess checks that the lease is unavailable while its owner is active,
even when they use different temporary directories. These cases assume
ordinary filesystem replacement.

```sh
formal/quint/node_modules/.bin/quint test formal/quint/sbom_finalize_test.qnt \
  --main=SbomFinalizeTest --backend=typescript --seed=1172
formal/quint/node_modules/.bin/quint test formal/quint/sbom_finalize_recovery_test.qnt \
  --main=SbomFinalizeRecoveryTest --backend=typescript --seed=1172
(cd formal/HoiminOracle && lake exe generate_sbom_finalize -- --check corpus/sbom-finalize.jsonl)
(cd formal/HoiminOracle && lake exe generate_sbom_finalize -- --check-recovery corpus/sbom-finalize-recovery.jsonl)
(cd formal/HoiminOracle && lake exe generate_sbom_finalize -- --sensitivity)
uv run --frozen --no-sync pytest tests/test_sbom_finalize_oracle.py
```

### SBOM assembly and manifest verification

During SBOM validation, assembly records the raw report digest, the companion
asset digest, and the lock claim from the validated report. It requires the
lock claims to agree and rehashes the admitted files. A changed, missing, or
empty file aborts before the command writes or accepts `SHA256SUMS`. The
report reader and both hashing passes check the opened file descriptor before
reading. On POSIX the nonblocking open prevents a named pipe from waiting for
a writer, including when a pipe replaces a regular file after the size probe.
The workflow finalizes each SBOM against the local lock file. Checksum assembly
checks agreement among the validated SBOMs. [Assembly implementation](../../tools/release.py).

Quint checks that every accepted manifest covers the SBOMs and companion
bytes that passed validation. The negative control accepts a changed
companion asset and violates the binding invariant. Lean proves the binding
for an arbitrary list of pairs, with digest equality represented as byte
identity, and proves that accepted assembly reads only regular inputs. A
blocking open violates the Quint invariant when an input is a named pipe.
Each read observes one opened file. A later writer may change a path
after its final hash. [Lean model](../HoiminOracle/ReleaseOracle/SbomAssemblyModel.lean).

The 34 generated cases exercise the real verifier and manifest writer.
They schedule file changes after validation or after a positive size probe
and check that rejection preserves the existing manifest. Eight cases use
actual named pipes in a subprocess during validation or rehashing. The corpus
retains the historical observations and the private-copy model. The main
replay drives assembly directly and checks that the lock claim comes from
the validation read. [Filesystem replay](../../tests/test_sbom_assembly_oracle.py).

```sh
formal/quint/node_modules/.bin/quint test formal/quint/sbom_assembly_test.qnt \
  --main=SbomAssemblyTest --backend=typescript --seed=1172
(cd formal/HoiminOracle && lake exe generate_sbom_assembly -- --check corpus/sbom-assembly.jsonl)
(cd formal/HoiminOracle && lake exe generate_sbom_assembly -- --sensitivity)
uv run --frozen --no-sync pytest tests/test_sbom_assembly_oracle.py
```

### Release checksum manifest

`ReleaseChecksum` compares two consumers of `SHA256SUMS`. The GitHub Release
verification step recomputes the SHA-256 digests of the validated release
inventory and requires the canonical bytes. The writer sorts filenames and
emits one lowercase hexadecimal digest, two spaces, a filename, and LF per
row. The PyPI preparation step parses all rows and checks for duplicate names
before comparing the wheel names and digests against the downloaded wheels.
It accepts reordered rows and alternate line breaks. Syntactically valid rows
for other assets participate in the duplicate check, and their digest values
are outside the wheel comparison. [Release verifier](../../tools/release.py), [PyPI preparation](../../tools/pypi_release.py).

The [Lean model](../HoiminOracle/ReleaseOracle/ReleaseChecksumModel.lean) proves
that a canonical manifest from well-formed entries with unique names passes
both checks when the downloaded wheel digests match. It checks the text grammar
and models Python's line boundaries, including CRLF and Unicode separators.
For parsed manifests the PyPI result depends on the wheel entries and their
digests, irrespective of their order. The Quint model compares a row-by-row
validator against the corresponding complete inventory rule. Its negative
control skips validation of non-wheel rows and admits a duplicate.
[Python `str.splitlines`](https://docs.python.org/3.14/library/stdtypes.html#str.splitlines).

PyPI reads the manifest in chunks of at most 64 KiB. It hashes the same raw
bytes it decodes, and checks UTF-8 through EOF, even after a row fails. It
reports a digest mismatch before a decoding error, and a decoding error before
a malformed or duplicate row. It keeps all seen filenames for duplicate
detection and retains only the wheel digests. Lean proves that the streaming
line framing and wheel projection agree with the whole-text model. The 22
stream replay cases include Unicode delimiters, split CRLF, duplicate non-wheel
rows, and trailing invalid UTF-8. Quint checks error precedence and completion
before returning any result. [PyPI scan model](pypi_manifest_scan.qnt).

The 21 generated cases supply validated release assets and wheels to both
entry points. The canonical case compares the bytes written by `checksums`
with the Lean rendering. The replay uses UTF-8 decoding for the PyPI process, matching
the model. It also checks that GitHub's verification leaves the manifest
bytes intact and that failed PyPI verification leaves the output absent.
The manifest model assumes the preceding release and wheel inventory checks
succeed. Wheel metadata validation and staging filesystem errors are
separate from the manifest comparison.

```sh
formal/quint/node_modules/.bin/quint test formal/quint/release_checksum_test.qnt \
  --main=ReleaseChecksumTest --backend=typescript --seed=1172
(cd formal/HoiminOracle && lake exe generate_release_checksum -- --check corpus/release-checksum.jsonl)
(cd formal/HoiminOracle && lake exe generate_release_checksum -- --sensitivity)
uv run --frozen --no-sync pytest tests/test_release_checksum_oracle.py
```

### Writing and verifying `SHA256SUMS`

After validating the assets and computing the canonical bytes, `checksums`
writes a private candidate on the destination filesystem. It checks the
transfer length and the bytes read back after closing the stream, then
replaces `SHA256SUMS`. Checksum calls sharing the same host temporary
directory use a lock keyed by the artifact directory's device and inode.
The inventory check recognizes the fixed staging directory only when its
contents pass the ownership check. Verification reads the public manifest
without reclaiming the stage. A write retry discards a recognized draft
before writing a fresh one. [Writer and verifier](../../tools/release.py).

Both readbacks check that the opened descriptor identifies a regular file
and request the expected length plus one byte. The extra byte detects an
otherwise matching prefix with trailing data. On POSIX, the nonblocking
open prevents a FIFO substituted after the path check from waiting for a
writer. The checksum readback model exercises path replacement before and
after opening. Its negative controls cover a blocking open, accepting an
exact prefix, unbounded reads, and reopening a replaced path.
[Quint readback model](release_checksum_readback.qnt).

Quint models open, transfer, close, replacement, and verification, followed by
at most one retry or verification. The negative control publishes a short
candidate and violates manifest preservation. Lean proves that any finite
sequence of failed write attempts preserves the public file and that a
successful write publishes the canonical bytes. The model assumes stable
input assets during each sequence and successful candidate cleanup. It covers
file visibility at the command boundary. Crash durability is outside the model.
[Lean model](../HoiminOracle/ReleaseOracle/ReleaseManifestWriteModel.lean).

The 22 Lean-generated Python cases run the actual `checksums` command
function. They inject faults at the file I/O boundaries, exercise replacement
of a directory, and compare the manifest after writes, verification, and
retries. The close fault is reported after the stream closes successfully.
The historical direct-write expectations remain in the corpus to show the
original failure. [Write replay](../../tests/test_release_manifest_write_oracle.py).
The [Quint recovery model](release_manifest_recovery.qnt) tracks the public
manifest and the ownership marker through process exit and retry. Its
negative control leaves an unmarked draft that blocks the retry. The Lean
recovery model proves that interruption before replacement preserves the
public file, interruption after replacement leaves verifiable bytes, and
read-only verification preserves the stage. A successful retry clears the
recognized draft and publishes canonical bytes.

Six Lean-generated cases terminate a real subprocess after creating the
marker, immediately before replacement, or immediately after replacement.
Each cut is exercised with both an absent and a previous manifest. The
replay compares the public path and stage after exit, read-only verification,
and a new write. This covers process exit on a running host. The recovery
model assumes stable assets and a stable artifact directory.

The [directory lease model](release_directory_lease.qnt) covers the shared
archive, checksum, wheel staging and PyPI parent lease, together with the
separate SBOM stage leases. Linux and macOS use an exclusive flock on the
directory. When a waiting SBOM writer acquires the lock on a removed directory,
it compares the acquired inode with the current pathname and reopens the
stage. Windows uses a named mutex keyed on the destination directory identity
and, for SBOM generation, the stage name. The models assume a local filesystem
and cooperating writers. [Lean proofs](../HoiminOracle/ReleaseOracle/ReleaseDirectoryLeaseModel.lean).

```sh
formal/quint/node_modules/.bin/quint test formal/quint/release_manifest_write_test.qnt \
  --main=ReleaseManifestWriteTest --backend=typescript --seed=1172
formal/quint/node_modules/.bin/quint test formal/quint/release_manifest_recovery_test.qnt \
  --main=ReleaseManifestRecoveryTest --backend=typescript --seed=1172
(cd formal/HoiminOracle && lake exe generate_release_manifest_write -- --check corpus/release-manifest-write.jsonl)
(cd formal/HoiminOracle && lake exe generate_release_manifest_write -- --check-recovery corpus/release-manifest-recovery.jsonl)
(cd formal/HoiminOracle && lake exe generate_release_manifest_write -- --sensitivity)
uv run --frozen --no-sync pytest tests/test_release_manifest_write_oracle.py
```

### Dispatch from GitHub Release to PyPI

`ReleaseDispatch` keeps the GitHub Release publish job result, the dispatch
command result, and the child workflow run separate. The automatic dispatch
requires the publish job's success, an enabled `PYPI_AUTO_PUBLISH` setting,
and an eligible push on `main`. The command sends the release tag, full build
commit SHA, and the SHA-256 of the confirmed checksum manifest, then requests
production publication through the normal TestPyPI gate. Each accepted
request in the model creates a distinct run. A retry can create another run
after a lost response, and an earlier unresolved request can still create its
run after the retry. These transport outcomes are inputs to the model.
[Release workflow](../../.github/workflows/release.yml), [GitHub dispatch endpoint](https://docs.github.com/en/rest/actions/workflows#create-a-workflow-dispatch-event).

The child uses the `main` revision captured for its own event. A re-run of that
child keeps the checkout SHA. Preparation resolves the exact release tag ref
and requires its commit to match the dispatched SHA before checking ancestry.
This check covers tags moved to another reachable commit while a dispatch is
pending. Manual recovery uses the exact tag and ancestry checks, with an
optional expected commit.
A fast-forward of `main` can still admit the original tag, and a new dispatch after a divergent
rewrite can fail the ancestry check even when an earlier child can stage it.
[Workflow dispatch event](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows#workflow_dispatch), [GitHub rerun semantics](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/re-run-workflows-and-jobs).

Preparation stops when the checkout lacks `refs/tags/<tag>`, including when a
local or remote-tracking branch has the same name. GitHub Release lookup and
provenance verification follow the ancestry check.
[Git revision syntax](https://git-scm.com/docs/gitrevisions).

[Lean](../HoiminOracle/ReleaseOracle/ReleaseDispatchModel.lean) connects the
automatic dispatch gate to the release publication model, proves that a lost
reply and accepted retry can create two runs, and proves that automatic
preparation admits only the dispatched commit reachable from the captured
checkout. Ten generated histories replay the actual
dispatch and preparation shell with a local service double and real Git ancestry
checks. The histories cover refusal, late acceptance, a repeated attempt after a
branch move, failed revision resolution, same-name refs, tag reassignment
while a request is pending, and manual recovery. They compare the commit
sent by the producer and the commit and artifact name emitted by preparation.

```sh
formal/quint/node_modules/.bin/quint test formal/quint/release_dispatch_test.qnt \
  --main=ReleaseDispatchTest --backend=typescript --seed=1172
(cd formal/HoiminOracle && lake exe generate_release_dispatch -- --check corpus/release-dispatch.jsonl)
(cd formal/HoiminOracle && lake exe generate_release_dispatch -- --sensitivity)
uv run --frozen --no-sync pytest tests/test_release_dispatch_oracle.py
```

### PyPI verification and propagation

`PyPIPropagation` models the clock samples and retry policy in
`verify_with_propagation`. The Quint instance uses a six-tick deadline and
four attempts to reach the deadline, the capped backoff, and the attempt
limit independently. The [Lean model](../HoiminOracle/ReleaseOracle/PyPIPropagationModel.lean)
uses configurable limits and records the production configuration of 600
seconds, 61 attempts, and backoff from 10 seconds up to 60 seconds.

Inspection returns absent only on HTTP 404 from the release metadata request.
An escaping 404 from a later operation, such as downloading a wheel or its
provenance, fails inspection. Post-upload verification may retry either
404 and restarts the full verification attempt. Other HTTP errors and
invalid publications terminate immediately. A verified result stands for a
successful full inventory, wheel, and provenance check. An absent result
describes the metadata lookup at inspection and can become stale while jobs wait
to upload.

Lean proves the attempt bound, the clipped backoff, and the deadline check
on the observed retry admission time. Once admitted, a verification can be
scheduled or finish after the deadline. The 16 generated replays join the
propagation state machine to the index-verification operations below. With a
simulated clock and local service replies, they run the actual inspection and
verification entry points. A late 404 on the second wheel causes a retry to
fetch the release metadata and verify the first wheel again. An incomplete
inventory on that retry ends verification immediately. The deadline cases
check the sleep requests and which attempt's error is returned, including a
sleep that overshoots the deadline. The signature services are substituted.

```sh
formal/quint/node_modules/.bin/quint test formal/quint/pypi_propagation_test.qnt \
  --main=PyPIPropagationTest --backend=typescript --seed=1172
(cd formal/HoiminOracle && lake build +ReleaseOracle.PyPIPropagationModel:o)
(cd formal/HoiminOracle && lake exe generate_pypi_propagation -- --check corpus/pypi-propagation.jsonl)
(cd formal/HoiminOracle && lake exe generate_pypi_propagation -- --sensitivity)
uv run --frozen --no-sync pytest tests/test_pypi_provenance.py tests/test_pypi_propagation_oracle.py
```

### PyPI index wheel observations

Post-upload verification hashes all staged wheels before its first metadata
request. The index inventory, downloaded bytes and attestation subjects must
all match those digests, including when a version-level 404 delays the first
successful metadata response. Inspection hashes the wheels after finding
release metadata. `Attestation.verify` also checks the subject digest against the
downloaded bytes. [Index verification](../../tools/pypi_provenance.py).

Lean proves that successful verification binds the metadata, download and
attestation subject to the same digest for every wheel, even if the staged
files change during verification. The model retains the historical
counterexample in which rereading the staged file allowed a replacement
download and attestation to pass against the original metadata. Quint
checks the digest invariant for a representative wheel and detects a
variant that accepts a replacement by taking the digest snapshot after a
version-level 404.
[Lean model](../HoiminOracle/ReleaseOracle/PyPIIndexVerificationModel.lean) ·
[Quint model](pypi_index_verification.qnt).

The index verifier creates each download and build signature bundle
exclusively. It hashes the current download through a regular-file handle for
each signature check. `PyPIIndexFileAccess` checks both orders of the build and
publish attestations, and requires the build identity check before returning
success. The Lean fixtures replay named pipes substituted before either
signature check, occupied paths linked to a separate file, and changed bytes
after the initial download hash. A local file failure ends that verification
attempt without a propagation wait. [File access model](pypi_index_file_access.qnt).

The replays compare the order of hashes, downloads and provenance checks
across three wheels. They use real bytes and the distribution digest checks
in `Attestation.verify`, with substitutes for external signature and build
verification services. A separate replay replaces a wheel and its index
metadata after a provenance 404 and asserts that the next attempt rejects
the replacement before downloading it. The propagation replays also replace
local bytes during the first metadata request or its retry wait. The verifier
rejects the replacement inventory and still accepts a publication that matches
the initial digests. [Index replays](../../tests/test_pypi_index_verification_oracle.py) ·
[Propagation replays](../../tests/test_pypi_propagation_oracle.py).

```sh
formal/quint/node_modules/.bin/quint test formal/quint/pypi_index_verification_test.qnt \
  --main=PyPIIndexVerificationTest --backend=typescript --seed=1172
formal/quint/node_modules/.bin/quint test formal/quint/pypi_index_file_access_test.qnt \
  --main=PyPIIndexFileAccessTest --backend=typescript --seed=1172
(cd formal/HoiminOracle && lake exe generate_pypi_index_verification -- --check corpus/pypi-index-verification.jsonl)
(cd formal/HoiminOracle && lake exe generate_pypi_index_verification -- --sensitivity)
uv run --frozen --no-sync pytest tests/test_pypi_index_verification_oracle.py
```

### Concurrent PyPI publication

`PyPIPublication` follows three dispatches of one immutable release across
TestPyPI and PyPI. Each index has a separate upload concurrency group for the
tag. A new pending upload replaces a prior pending upload. A running upload
keeps its slot. Inspection and post-upload verification can run while another
dispatch holds the slot. [GitHub Actions concurrency](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/control-workflow-concurrency).

Each upload uses its own earlier inspection result. If two inspections report
absence, the second uploader can encounter filenames already accepted by the
index. The pinned action rejects duplicates with `skip-existing` disabled.
Each modeled reply is the uploader's terminal result for one file after any
transport retries. Each accepted wheel remains stored if a later transfer
fails or its response is lost. When the client exits with an unresolved
submission, the model allows that file to be accepted while another job holds
the slot. A fresh inspection can reuse an existing release only after
complete verification. Even a skipped upload job must pass the separate
TestPyPI verification before its dispatch can progress to PyPI.
[Pinned upload action](https://github.com/pypa/gh-action-pypi-publish/blob/7245906fb61fa33a13554f9d5fb856fe61758086/action.yml),
[PyPI file immutability](https://docs.pypi.org/publishing/troubleshooting/).

Only the pinned upload action uses `continue-on-error`. The dependent verifier
runs after normal upload completion, a skipped upload based on verified reuse,
or an uploader error. It still checks the exact inventory, downloaded bytes and
both attestations. A failed artifact download, cancelled job, or failed
inspection blocks the relevant dependent job.
[GitHub Actions step outcomes](https://docs.github.com/en/actions/reference/workflows-and-actions/contexts#steps-context).

The [Lean model](../HoiminOracle/ReleaseOracle/PyPIPublicationModel.lean)
proves how the running and pending slots change and how a batch preserves
previously accepted files. It distinguishes a failed publisher job from an
upload action that returns an error. A dispatch can enter production only
after its own successful TestPyPI verification. The model takes authentication
and cryptographic verification outcomes as inputs.
For TLC, the three dispatch IDs are assigned in order of entry because the
transitions use them only for identity. TLC omits the upload result field
used in trace assertions. The upload reply still determines whether the
batch continues, which bytes persist, and when verification can start.

Sixteen generated workflow cases run the actual inspection and verification
commands. They check the upload step outcome and the resulting job dependencies
against Lean. A lost reply after the final wheel can be reconciled in the same
dispatch. A partial TestPyPI result fails verification and blocks production.
The cases also cover an inspection output write failure, a failed artifact
download, and the production opt-in.

The transport replays use a shared simulated index and pinned Twine. After the
first dispatch stores every wheel, an injected stale 404 makes the second
dispatch start uploading. Twine stops at the duplicate. The verification
command then reuses the complete index release. The visible control skips
the upload. A lost response for the first dispatch's last wheel also leaves
the stored release available for verification.
[Quint schedule](pypi_publication_test.qnt) · [Replay](../../tests/test_pypi_upload_transport_oracle.py).

```sh
formal/quint/node_modules/.bin/quint test formal/quint/pypi_publication_test.qnt \
  --main=PyPIPublicationTest --backend=typescript --seed=1172
(cd formal/HoiminOracle && lake build +ReleaseOracle.PyPIPublicationModel:o)
(cd formal/HoiminOracle && lake exe generate_pypi_publication -- --check corpus/pypi-publication.jsonl)
(cd formal/HoiminOracle && lake exe generate_pypi_publication -- --sensitivity)
uv run --frozen --no-sync pytest tests/test_pypi_release.py tests/test_pypi_provenance.py tests/test_pypi_publication_oracle.py
```

### Preparing and retrying wheel uploads

The pinned publication action uses Twine 7.0.0 and leaves `skip-existing`
disabled. Twine issues up to five upload requests for a wheel when it receives
5xx responses. A connection error returned by the HTTP session ends the batch.
These observations start at Twine's request boundary, after any connection
handling inside the HTTP adapter. [Publisher pin](https://github.com/pypa/gh-action-pypi-publish/blob/7245906fb61fa33a13554f9d5fb856fe61758086/requirements/runtime.txt#L593) · [Twine retry loop](https://github.com/pypa/twine/blob/7.0.0/twine/repository.py#L148).

The Lean model proves the per-wheel request bound and that a stored filename
survives a duplicate response. In a scripted case, the index records the last
wheel before the client receives a 503. The retry gets a duplicate response,
so the upload command fails with all three wheels retained. A fresh inspection
can verify that complete inventory. If only some wheels were retained and are
already visible, a fresh inspection rejects the incomplete inventory.

The action runs `twine check` before generating publish attestations. Twine
then constructs every upload input before the first request. Invalid metadata
or a description that fails rendering stops the check. Missing or malformed
attestation files can stop upload preparation after a successful check. Lean
proves that both failures leave the index contents unchanged in the model.
[Publisher script](https://github.com/pypa/gh-action-pypi-publish/blob/7245906fb61fa33a13554f9d5fb856fe61758086/twine-upload.sh#L164) · [Twine package preparation](https://github.com/pypa/twine/blob/7.0.0/twine/commands/upload.py#L128).

Twine accepts a wheel with only the publish attestation. A replay supplies all
three wheels and leaves the last build attestation out of the upload inputs.
Twine sends all three wheels. When the local index response retains only the
publish attestation for the last wheel, Hoimin's fresh inspection rejects it.
The replay supplies publish attestation files at the point where the action
would write them. [Publisher attestation generation](https://github.com/pypa/gh-action-pypi-publish/blob/7245906fb61fa33a13554f9d5fb856fe61758086/attestations.py#L83) · [Index inspection](../../tools/pypi_provenance.py#L55).

Inspection now refuses an archive with only two wheels when the index returns
404. The transport replay invokes Twine directly to reproduce the former
result. Twine completes for those two wheels, whether or not the third wheel's
build attestation was in the archive. The signer is represented by publish
attestation files for the wheels that exist. After the simulated index accepts
the two uploads, verification with the same archive fails the local wheel
count. A later inspection with all three local wheels rejects the index's
partial inventory. [Twine input grouping](https://github.com/pypa/twine/blob/7.0.0/twine/commands/__init__.py#L61) · [Replay](../../tests/test_pypi_upload_transport_oracle.py).

Eighteen fixtures compare request order, multipart wheel bytes and parsed attestations,
command outcome, and the retained inventory against Twine with its HTTP
requests intercepted locally. The normal Python suite exercises the real
inspection of each generated inventory. The Twine command replay runs when the
pinned dependency is available. [Lean model](../HoiminOracle/ReleaseOracle/PyPIUploadTransportModel.lean) · [Twine batch loop](https://github.com/pypa/twine/blob/7.0.0/twine/commands/upload.py#L168).

Six additional cases exercise a proposed recovery procedure for a partial
publication. With the complete local release available, it verifies every
listed filename, its digest and downloaded bytes, and both attestations
before selecting the files absent from the listing. For a verified two-wheel
release, the pinned Twine sends only the third wheel and its attestations.
The replay verifies all three after the simulated index accepts the upload.
A mismatched digest, missing attestation, or unexpected filename stops the
procedure before upload. A complete verified release needs no requests to
upload. Lean proves that the recovery plan includes only missing filenames
and that each listed file passes verification before a plan is returned.
[Recovery replay](../../tests/test_pypi_upload_transport_oracle.py) · [PyPI upload API](https://docs.pypi.org/api/upload/).

If the listing has not caught up and already accepted the third file, the
server can refuse the recovery upload as a duplicate and preserve all three
files. The replay then verifies the complete release from a fresh listing.
A filename previously used and deleted may also be refused by PyPI. Current
release policy rejects partial inventories. The recovery procedure runs only
in the local tests. [PyPI filename rules](https://docs.pypi.org/publishing/troubleshooting/#why-am-i-getting-a-filename-or-contents-already-exists-or-filename-has-been-previously-used-error) · [Release recovery policy](../../docs/development/releases/pypi-publishing.md#failures-and-recovery).

```sh
(cd formal/HoiminOracle && lake exe generate_pypi_upload_transport -- --check corpus/pypi-upload-transport.jsonl)
(cd formal/HoiminOracle && lake exe generate_pypi_upload_transport -- --sensitivity)
uv run --frozen --no-sync --with 'twine==7.0.0' pytest tests/test_pypi_upload_transport_oracle.py
```

### Wheel metadata for smoke checks and PyPI preparation

Both entry points retain the header records of ordinary `METADATA` and read
its description to the end to check UTF-8 and the ZIP CRC. A CRC error takes
precedence over a decoding error. Metadata with a structured MIME body still
uses the complete email parser. Lean proves that processing chunks of
physical lines retains exactly the initial header records. Eighteen generated
ZIP cases exercise the shared reader, including folded headers, line endings,
and errors in the description. Quint checks that the reader reaches the end
of the member before returning headers and rejects early acceptance, retained
body records, and incorrect error precedence.
[Metadata reader](../../tools/wheel_metadata.py) ·
[Read model](wheel_metadata_read.qnt).

`WheelValidation` models the checks inside `prepare_wheels` after release
metadata, filenames, and the checksum manifest have been admitted. It processes
the wheels in filename order, checking each digest before opening that wheel.
An error in an earlier wheel can therefore precede a later digest mismatch.
The batch reaches staging only after every wheel passes. The Quint transitions
track validation steps and retain a failure reason for the first rejected
wheel. [PyPI preparation](../../tools/pypi_release.py).

The [Lean model](../HoiminOracle/ReleaseOracle/WheelValidationModel.lean) proves
that accepted archives have unique member paths and exactly the expected
`.dist-info/METADATA` path. It proves that the shared smoke requirements follow
from the preparation metadata checks. Both checks require exactly one
`Requires-Python` and one `License-Expression` header, and require
`Requires-Dist` to be absent. Sorting the comma-separated Python specifiers
after removing ASCII spaces preserves the number of parts and header values.
`License-File` declarations are compared as a set, so repeating an existing
declaration gives the same set. License bodies are compared byte for byte
after replacing CRLF with LF. The reader compares chunks of at most 64 KiB,
carries a final CR into the next chunk, and reads through EOF even after a
mismatch, so a broken ZIP member reports its CRC error. Lean proves the
normalized comparison is independent of chunk boundaries. Eighteen generated
license cases exercise the Python scanner with the specified read boundaries.
Quint checks the read bound, the exact normalized verdict, and CRC verification
before a result. [License read model](wheel_license_read.qnt).

The wheel validation model uses the headers returned by the email parser and
ZIP member names as inputs. [Python email parser](https://docs.python.org/3.14/library/email.parser.html).

The 34 generated cases replay the metadata checks and the preparation entry
point with ZIP fixtures. The replay checks the first preparation error and
whether `dist` exists. A successful case compares the staged files byte for
byte with the input wheels.
The checks cover duplicate members unrelated to metadata, CRC failures while
reading metadata or license files, invalid metadata encoding, duplicate
fields, empty and nonempty dependency headers, license declaration and body
differences, and ordering between file digest and wheel validation errors.

```sh
formal/quint/node_modules/.bin/quint test formal/quint/wheel_validation_test.qnt \
  --main=WheelValidationTest --backend=typescript --seed=1172
(cd formal/HoiminOracle && lake exe generate_wheel_validation -- --check corpus/wheel-validation.jsonl)
(cd formal/HoiminOracle && lake exe generate_wheel_validation -- --sensitivity)
uv run --frozen --no-sync pytest tests/test_wheel_validation_oracle.py
```

### PyPI wheel preparation directory

`prepare_wheels` checks the entire batch, copies the wheels in filename order
into a private directory on the output filesystem, and verifies their digests
and metadata against the approved batch. Inputs and verification reads check
the opened descriptor. On POSIX a FIFO is refused without waiting for its
writer. A wheel copy creates its draft exclusively so an existing link
cannot cause another file to be truncated. The command publishes the
directory in one exclusive rename. Linux uses `renameat2` with
`RENAME_NOREPLACE`, macOS uses
`renamex_np` with `RENAME_EXCL`, and Windows uses `os.rename`. A filesystem
that refuses exclusive rename fails publication.
[Wheel preparation](../../tools/pypi_release.py).

The Lean model composes batch validation with the release wheel copy model.
It proves that a rejected batch never attempts directory creation, a failed
transfer attempts an ordered prefix of the copies, and each accepted copy
matches the approved input. Its earlier directory-claim model also covers
cleanup after reported transfer errors. Quint's negative controls retain a
partial output and accept a changed copy. The fixtures use real wheel ZIPs,
checksums, metadata checks and destination files.
[PyPI preparation model](../HoiminOracle/ReleaseOracle/PyPIWheelPreparationModel.lean).

The [file access model](pypi_wheel_file_access.qnt) covers FIFO reads,
exclusive creation, and retries when a foreign draft remains. Before
publication, every draft entry must be a regular file with a single link,
and the list of names must match the approved inventory. Its negative
controls wait for a FIFO, overwrite a linked draft, discard a foreign
entry, and publish a draft with an extra wheel. Twelve Lean-generated
cases check the public directory and peer files. Unexpected linked or
nonregular entries are retained for inspection. Normal reclamation resumes
after those entries have been removed.

The [publication model](pypi_directory_publication.qnt) checks that an
interrupted private copy leaves the public path available and that one writer
wins when two validated directories compete for the same path. The negative
control overwrites an empty directory created by another writer. Lean proves
that publication preserves any existing destination and that process exit
after publication preserves the complete bundle.

The [directory identity model](pypi_draft_identity.qnt) checks the draft
identity immediately before the exclusive rename and the published directory
before reporting success. Each new stage records its draft's filesystem
identity before copying. If the source has been substituted, the operation
refuses it and recovery retains the replacement. A substitution observed after
the rename also fails the preparation step and leaves the directory found at
the public path in place. Retirement of that entry requires external removal.
The checks bracket the rename, which acts on names. Four Lean-generated
fixtures substitute regular lookalike directories and directory symlinks at
both boundaries and verify refusal, preservation and retry after removal.
The same model checks child creation through an open draft directory and
requires matching published bytes before success. The POSIX replay moves the
draft just before creating a wheel and checks that the bytes go to the open
directory. Wheel preparation and attestation staging use the draft identity
captured at reservation for child creation and cleanup in that attempt.
Replays substitute a marked stage and separately substitute a draft while
rewriting its receipt. The replacement stays intact and receives no files.
The publication replays change a wheel or an attestation after
the draft checks and exercise the second SHA-256 check on the public files.
These checks finish while the parent lease is still held. A mismatching entry
at the public path remains in place when the command reports failure.

The [published readback model](pypi_published_readback.qnt) follows two files
through the initial inventory, hashing, and the final comparison of file
identities and change indicators. A matching hash is required for each file.
The verifier keeps each hashed file open through the final comparison. On
Windows it opens the verified files with read sharing for that interval.
Readback checks the installed directory's identity before taking the inventory.
On POSIX, the inventory, file opens, and final comparison use that directory
descriptor. Two replays temporarily present matching bytes in a replacement
directory, before the directory open and before the inventory read.
Three Lean-generated replays cover an edit during a hash, an edit to a
previously hashed file, and a replacement with the same bytes. Quint's
negative control accepts a stale checksum after an earlier file changes.
The verification observes the installed files through its final comparison.
[Windows file sharing](https://learn.microsoft.com/en-us/windows/win32/api/fileapi/nf-fileapi-createfilew).

The [reclamation model](pypi_stage_reclamation.qnt) follows a stage reserved
for one output name. Linux and macOS lock the destination parent directory.
Windows uses a named mutex for the identity of that directory. A writer holds
the lease while reclaiming, copying, and publishing. The lease coordinates
processes on the same host with a stable destination parent. Under it, a retry
reclaims an empty reserved directory or a marked directory containing only
regular, single-link wheel and attestation drafts. New markers also require the
recorded draft identity. Empty markers from earlier releases remain readable.
Reclamation removes the
draft before its marker. A successful retry leaves the reserved path absent,
including when the publication itself already succeeded and a retry reports
the existing destination.

Quint detects a mutant that reclaims a live writer's draft. Lean proves that
an interrupted cleanup leaves a reclaimable stage and that claiming and
reclaiming a stopped stage preserves the published directory. Five
Lean-generated cases terminate an actual preparation process before the
marker, during transfer, on either side of publication, and during discard.
The replay checks the reserved path and the public directory after each retry.
[Stage ownership](../../tools/pypi_staging.py).

The release workflow calls `pypi_provenance.stage`, which prepares the wheel
copies in a private directory before requesting attestations. The replays
change an actual wheel ZIP between initial validation and copying. They
verify rejection before attestation retrieval, including when the source
manifest has already been rewritten to match the new wheel. Another fixture
uses different metadata at the initial validation and copies the approved
bytes with invalid metadata. The second metadata check rejects those bytes
before publication. [Outer staging implementation](../../tools/pypi_provenance.py) · [Replay](../../tests/test_pypi_provenance.py) · [Metadata replay](../../tests/test_pypi_wheel_preparation_oracle.py).

```sh
formal/quint/node_modules/.bin/quint test formal/quint/pypi_wheel_preparation_test.qnt \
  --main=PypiWheelPreparationTest --backend=typescript --seed=1172
formal/quint/node_modules/.bin/quint test formal/quint/pypi_directory_publication_test.qnt \
  --main=PyPIDirectoryPublicationTest --backend=typescript --seed=1172
formal/quint/node_modules/.bin/quint test formal/quint/pypi_draft_identity_test.qnt \
  --main=PyPIDraftIdentityTest --backend=typescript --seed=1172
formal/quint/node_modules/.bin/quint test formal/quint/pypi_published_readback_test.qnt \
  --main=PyPIPublishedReadbackTest --backend=typescript --seed=1172
formal/quint/node_modules/.bin/quint test formal/quint/pypi_stage_reclamation_test.qnt \
  --main=PyPIStageReclamationTest --backend=typescript --seed=1172
(cd formal/HoiminOracle && lake exe generate_pypi_wheel_preparation -- --check corpus/pypi-wheel-preparation.jsonl)
(cd formal/HoiminOracle && lake exe generate_pypi_wheel_preparation -- --check-publication corpus/pypi-directory-publication.jsonl)
(cd formal/HoiminOracle && lake exe generate_pypi_wheel_preparation -- --sensitivity)
uv run --frozen --no-sync pytest tests/test_pypi_wheel_preparation_oracle.py
uv run --frozen --no-sync pytest tests/test_pypi_provenance.py -k stage_checks_copied_wheel_against_available_attestation
```

### Build attestation subjects

The release workflow emits the names and digests returned by checksum
verification as step outputs. The aggregate attestation uses all thirteen
entries, including the SHA-256 of `SHA256SUMS` itself. Each PyPI build
attestation uses the name and digest of its corresponding wheel. Before
checking the aggregate signature and identity, the verification step
requires every approved name to match its own digest.
[Release workflow](../../.github/workflows/release.yml).

Lean proves that the signing inputs are independent of later file
observations and that verification requires each approved name and
digest. Quint allows edits before checksum verification and between
signing and verification. For a given name, the model represents four
possibilities for its file contents: absent, the approved digest for that
name, a digest approved for another name, and an unapproved digest.
Its counterexamples cover rereading bytes to choose subjects, ignoring a
missing file, and accepting swapped filenames
because both digests appear somewhere in the signed statement. Eleven
Lean-generated cases replay the actual workflow commands, using a local
stand-in for cryptographic verification and the pinned action's subject
selection rules. They compare the aggregate and individual subject sets
against the hashes of all original fixture files.
[Lean model](../HoiminOracle/ReleaseOracle/ReleaseAttestationModel.lean) ·
[Replays](../../tests/test_release_attestation_oracle.py) ·
[Pinned subject selection](https://github.com/actions/attest/blob/1e69f48acb82d1966a394da916b4c1698aa569d6/src/subject.ts).

```sh
formal/quint/node_modules/.bin/quint test formal/quint/release_attestation_test.qnt \
  --main=ReleaseAttestationTest --backend=typescript --seed=1172
(cd formal/HoiminOracle && lake exe generate_release_attestation -- --check corpus/release-attestation.jsonl)
(cd formal/HoiminOracle && lake exe generate_release_attestation -- --sensitivity)
uv run --frozen --no-sync pytest tests/test_release_attestation_oracle.py
```

### Original build attestation selection

[The Lean chooser](../HoiminOracle/ReleaseOracle/BuildAttestationChoiceModel.lean)
models the selection of one original build attestation for a wheel. Every
record must decode, and only attestations with the exact single wheel subject
can qualify. Every candidate with that subject must pass authentication.
On success, Lean proves that the chosen attestation is the least serialized
candidate and remains the same when records are reordered. The model uses
a rank that preserves the serialization order, and a verification result
that combines the two calls made by the staging code. The staging tests use
distinct candidate serializations in both orders and check rejection of an
invalid matching candidate that follows a valid one. They exercise the real
bundle conversion with signature services substituted locally.

```sh
(cd formal/HoiminOracle && lake build +ReleaseOracle.BuildAttestationChoiceModel:o)
```

### Staging verified wheels for PyPI

The [release source model](pypi_release_source.qnt) pins the release found
by tag and downloads its required assets by ID. Staging requires a fresh
response for that same release with the expected tag, full-release status,
and unchanged asset names and IDs. A separate Git reference read must resolve the
current tag to the checkout's commit. When the dispatch supplied a manifest
SHA-256, the exact bytes used to validate the wheels must match it. Lean proves
that the download evidence agrees with both asset snapshots and that the
staging gate requires the tag commit and the dispatched manifest. Manifest and
signature checks still apply when a GitHub digest is absent. The local workflow
replay includes replacement assets at the same commit, a manifest changed after
download, an annotated tag, and a release becoming a prerelease. The Quint
model follows the manifest's wheel name and digest through preparation,
attestation lookup and final copying. Changing the order of the Linux tags
after selection fails even when the asset ID stays the same. Lean proves each authorized wheel, attestation
subject and copied wheel use the manifest digest. The workflow replay changes
a prepared wheel before or during attestation lookup. The release and Git
tag reads can observe different points in time.
[GitHub release assets](https://docs.github.com/en/rest/releases/assets#get-a-release-asset) ·
[Git references](https://docs.github.com/en/rest/git/refs#get-a-reference).

`BuildAttestationStaging` follows verification of the three wheel and
attestation pairs, copying files, cleaning the private directory, writing job
outputs, and uploading the artifact. The command checks every copied wheel
and attestation against the verified bytes before the exclusive rename to
`dist`. Staging copies only the six approved files. The draft directory
keeps the attributes assigned at creation. A contender can claim the
destination during verification or copying and retains its files.

`BuildAttestationFileAccess` checks the file operations within staging and
pre-upload inspection. The staging process refuses FIFOs when it opens
downloaded bundles and wheel payloads. It creates signature bundles, sidecars,
and copied files exclusively. After checking the copied digests, it checks
the draft again for hard links. A draft containing a foreign entry is retained
and retries fail until that entry is removed. File mode and supported timestamp
updates use the same open handles as the copy. Replacing the completed draft
file with a hard link before those updates leaves the linked file's attributes
intact and blocks publication. The pre-upload check refuses a
FIFO substituted after the layout check and preserves the staged artifact.
The Lean corpus drives these cases through the Python entry points with named
pipes and hard links. Quint's negative tests cover waiting on a FIFO, truncating
a linked file, publishing a linked draft, and discarding a foreign entry.

The [Lean model](../HoiminOracle/ReleaseOracle/BuildAttestationStagingModel.lean)
proves that a reported copy failure with successful removal leaves the output
absent. The private-copy model also leaves the output absent when discarding
an incomplete candidate is refused. The generated corpus keeps both
observations. The tests inject a prefix transfer failure, a digest mismatch
after all six files were copied, file metadata errors, and a refusal to remove
the private candidate.
Successful staging requires verification, six complete files, and successful
private-directory cleanup. If the copy and rename succeeded and only cleanup
failed, all six published files remain.

The workflow proceeds to TestPyPI inspection after `pypi-prepare` succeeds.
That job requires the staging command, output writing and artifact upload to
succeed. The Quint model includes an upload that stores the artifact and then
reports failure. The `trustsCopiedBytesStep` check violates `Safety` by
allowing inspection after the draft fails verification. The workflow test checks the step
order and the job dependency locally. [Release workflow](../../.github/workflows/release.yml).

The workflow step appends the tag, commit and artifact name to `GITHUB_OUTPUT`.
Lean proves that an incomplete append blocks upload. Local Bash replays use the
actual workflow step with scripted staging results. They check the exact bytes
retained and the exit status when opening the output fails, when writing stops
partway through a line, and when the payload exactly fits. At a file-size limit
already reached before the first append, the Linux replay retains zero new bytes
and the macOS replay retains the first line. Both report failure. The upload
gate is checked against the workflow's default success condition.

The artifact name includes `GITHUB_RUN_ID`, `GITHUB_RUN_ATTEMPT`, and the
release commit. When an artifact is stored but its upload reports failure,
rerunning preparation selects a new name while the previous artifact remains
retained. Dependent jobs use the ID emitted by the successful upload step.
A downstream-only rerun retains that receipt while its artifact is available.
The Bash replay checks the names for two attempts of the same run. Lean and
Quint check the conflict that would result from reusing the prior attempt's
name with replacement disabled.
[GitHub Actions run variables](https://docs.github.com/en/actions/reference/workflows-and-actions/variables) · [Pinned upload action](https://github.com/actions/upload-artifact/blob/cf430e030ddbb5b0abf93d22962f4752f3646cd9/action.yml).

```sh
formal/quint/node_modules/.bin/quint test formal/quint/build_attestation_staging_test.qnt \
  --main=BuildAttestationStagingTest --backend=typescript --seed=1172
formal/quint/node_modules/.bin/quint test formal/quint/build_attestation_file_access_test.qnt \
  --main=BuildAttestationFileAccessTest --backend=typescript --seed=1172
(cd formal/HoiminOracle && lake exe generate_build_attestation_staging -- --check corpus/build-attestation-staging.jsonl)
(cd formal/HoiminOracle && lake exe generate_build_attestation_staging -- --sensitivity)
uv run --frozen --no-sync pytest tests/test_pypi_provenance.py tests/test_pypi_release.py tests/test_release_dispatch_oracle.py
```

### Creating the PyPI publication artifact

The preparation job gives the pinned upload action `dist/*` with
`if-no-files-found: error`. The action rejects an empty selection. A nonempty
selection can lack a wheel or an original build attestation. The SDK rejects a
selected file that disappears before it builds the ZIP specification. A file
that disappears after the specification can instead produce an `ENOENT`
warning and be omitted while the ZIP is finalized. This can finalize even an
empty ZIP if the only selected file disappears. [Pinned upload action](https://github.com/actions/upload-artifact/blob/cf430e030ddbb5b0abf93d22962f4752f3646cd9/src/upload/upload-artifact.ts#L22) · [Artifact SDK version](https://github.com/actions/upload-artifact/blob/cf430e030ddbb5b0abf93d22962f4752f3646cd9/package-lock.json#L40).

Nine generated cases compare selected entries, the resulting archive, and
Hoimin's inspection. The upstream replay runs the pinned Action and SDK on
local files, removes a file at the specified boundary, and captures the real
ZIP bytes in place of blob storage. It compares the digest sent to simulated
finalization with the archive's digest. A finalized ZIP with two wheels fails
the local inventory check before authorizing an upload to an absent release.
[Lean model](../HoiminOracle/ReleaseOracle/PyPIArtifactHandoffModel.lean).

```sh
(cd formal/HoiminOracle && lake exe generate_pypi_artifact_producer -- --check corpus/pypi-artifact-producer.jsonl)
(cd formal/HoiminOracle && lake exe generate_pypi_artifact_producer -- --sensitivity)
uv run --frozen --no-sync pytest tests/test_pypi_artifact_producer_oracle.py
```

Use Node 24 for the upstream replay to match the pinned upload action.
Run `npm ci` in the directory containing its package files.
[Upload action runtime](https://github.com/actions/upload-artifact/blob/cf430e030ddbb5b0abf93d22962f4752f3646cd9/action.yml#L67-L69).

```sh
replay_root=$(mktemp -d)
trap 'rm -rf -- "$replay_root"' EXIT
action_source=https://raw.githubusercontent.com/actions/upload-artifact/cf430e030ddbb5b0abf93d22962f4752f3646cd9
mkdir -p "$replay_root/src/upload" "$replay_root/src/shared"
for file in package.json package-lock.json src/upload/{upload-artifact,input-helper,constants}.ts src/shared/{search,upload-artifact}.ts; do
  curl -fsS "$action_source/$file" -o "$replay_root/$file" || exit 1
done
(cd "$replay_root" && npm ci --omit=dev --ignore-scripts --no-audit --no-fund)
HOIMIN_ARTIFACT_PRODUCER_REPLAY_ROOT="$replay_root" uv run --frozen --no-sync pytest tests/test_pypi_artifact_producer_oracle.py
```

### Downloading the PyPI publication artifact

The release jobs download the raw ZIP identified by the preparation job's
upload receipt. The pinned action checks the catalogue digest when available.
The next step checks the SHA-256 output by the uploader before extracting those
same bytes into `dist`. The download can succeed with fewer than three wheels
or with a missing local build attestation.
[Pinned download action](https://github.com/actions/download-artifact/blob/9000827ccba6bdab643e8b6fd33ac0654aef8333/src/download-artifact.ts#L171).

The [artifact identity model](pypi_artifact_identity.qnt) checks separate
inspection and publication reads. Both use one artifact ID, and an absent
receipt or an unavailable ID fails before extraction. A same-name replacement
can have a valid digest for its own bytes. The name-lookup negative control
selects it after the old bundle has passed inspection. Lean proves that two
successful reads of a producer receipt select the same ID. Five generated
cases replay the selectors for inspection, upload, and verification on both
indexes, with an optional check against the pinned action.

The [archive receipt model](pypi_archive_receipt.qnt) checks that both
inspection and publication extract the archive recorded by the preparation
job. Its negative control trusts the catalogue alone and can accept different
bytes after inspection. Lean proves that two archives accepted against the
same producer receipt have the same symbolic byte identity. Generated cases
execute the workflow's verifier. The pinned-action replay also checks raw
downloads with a matching or missing catalogue digest.

On a metadata 404, inspection requires the three expected wheels and their
three original build attestations as regular files. It checks each
attestation's predicate, single wheel subject, digest, signature, and
original build identity before writing `published=false`. The build policy
binds the repository, workflow, source and signer commit, and GitHub-hosted
runner. A visible release uses three-wheel index verification and reads
attestations from the index. [Inspection implementation](../../tools/pypi_provenance.py) · [Workflow upload conditions](../../.github/workflows/release.yml#L855).

Eighteen companion Lean-generated cases cover ZIP extraction,
digest outcomes, and the inspection CLI. The replays compare the value
written to `GITHUB_OUTPUT` with the publisher's step conditions. They use
fixture proofs whose signature and commit checks are supplied locally. For
both indexes the real CLI parses the staged attestations and checks the
wheel subjects and digests. A separate unit check exercises a directory
and a symbolic link at a required attestation pathname. The optional
upstream ZIP replay runs the pinned action and SDK against local archives
before passing the extracted files to the same inspector.
[Lean model](../HoiminOracle/ReleaseOracle/PyPIArtifactHandoffModel.lean) · [Replay](../../tests/test_pypi_artifact_handoff_oracle.py).

Quint explores archive delivery, index lookup, and inspection. Its negative
controls accept a missing wheel or trust proof filenames alone. Lean proves
that allowing an upload requires an absent release, the exact required
inventory, and valid original build evidence for each platform. The model
treats cryptographic verification as an observation.

```sh
formal/quint/node_modules/.bin/quint test formal/quint/pypi_artifact_inspection_test.qnt \
  --main=PyPIArtifactInspectionTest --backend=typescript --seed=1172
formal/quint/node_modules/.bin/quint test formal/quint/pypi_artifact_identity_test.qnt \
  --main=PyPIArtifactIdentityTest --backend=typescript --seed=1172
(cd formal/HoiminOracle && lake exe generate_pypi_artifact_handoff -- --check corpus/pypi-artifact-handoff.jsonl)
(cd formal/HoiminOracle && lake exe generate_pypi_artifact_handoff -- --sensitivity)
uv run --frozen --no-sync pytest tests/test_pypi_artifact_handoff_oracle.py
```

Use Node 24 for the upstream replay to match the pinned download action.
The replay transforms TypeScript enums with the `node:module` API. Node 26
removed that transformation mode. Place the pinned sources in a temporary
directory and run the installation there so npm uses the action's locked root
package. [Download action runtime](https://github.com/actions/download-artifact/blob/9000827ccba6bdab643e8b6fd33ac0654aef8333/action.yml#L50-L52) · [Node.js module API](https://nodejs.org/download/release/v26.8.2/docs/api/module.html#modulestriptypescripttypescode-options).

```sh
replay_root=$(mktemp -d)
trap 'rm -rf -- "$replay_root"' EXIT
action_source=https://raw.githubusercontent.com/actions/download-artifact/9000827ccba6bdab643e8b6fd33ac0654aef8333
for file in package.json package-lock.json; do
  curl -fsS "$action_source/$file" -o "$replay_root/$file" || exit 1
done
for file in download-artifact.ts constants.ts; do
  curl -fsS "$action_source/src/$file" -o "$replay_root/$file" || exit 1
done
(cd "$replay_root" && npm ci --omit=dev --ignore-scripts --no-audit --no-fund)
HOIMIN_ARTIFACT_REPLAY_ROOT="$replay_root" uv run --frozen --no-sync pytest tests/test_pypi_artifact_handoff_oracle.py
```

`DiskObservation` adds three-input histories of threshold observations,
measurement failures, and dispatch requests. Its six measurement representatives
include both exact thresholds, simultaneous limits, a changed duration, and changed
byte values. The state retains complete primary evidence and ordered, deduplicated
secondary evidence. `priorityStep`, `duplicateStep`, and `failureStep` exercise
these paths deliberately. `DiskObservationReplace` must produce a semantic
counterexample when a later failure replaces the first primary reason.

The isolated Connect workspace replays this model against public `DiskLifecycle`
calls with state comparison after every step. Ordinary Rust tests replay seven
fixed ITF histories. Seed PBT generates live histories; byte-history PBT and the
`disk_observation` fuzz target extend to full-width byte counters, measurement
durations and error identities, with at most 128 commands. The fuzz target uses
25-byte records and shares its driver with both replay harnesses. It checks first
failure preservation, secondary uniqueness, and stopped dispatch admission.
These are simulated observations; no test fills the real filesystem.

See the [design](../../docs/development/work/quint-live-lifecycles/design.md),
[plan](../../docs/development/work/quint-live-lifecycles/plan.md), and
[review evidence](../../docs/development/work/quint-live-lifecycles/review.md).

`BudgetConnect` supplies typed live commands to the same `BudgetModel` transitions
used by `BudgetExtended` (four successful reservations, capacity two per kind).
It generates at most eight commands. `reuseStep` covers a rejected reservation,
release, duplicate release, unknown ID, zero-sized reservation and allocation
after rejection; `zeroStep` fills the workload with zero-sized reservations and
releases them out of order. The existing TLC checks establish the underlying
finite model's invariants; Connect also checks `Safety` on generated histories.
The command wrapper is not a separate exhaustive Rust proof.

The Connect state compares real returned IDs, reservations visible through public
ID queries, inferred released IDs, totals for all three budget kinds, and actual
result codes. IDs 0–4 and all returned IDs are queried; no private ledger fields
are exposed. A negative control reports a successful release without calling
the real API and must fail the framework's state comparison. Seed PBT adds live
histories alongside the existing fixed ITF, independent journal PBT, and
`budget_ledger` fuzz target. Ordinary tests remain offline.

| Model | Finite domain | Rust correspondence | Negative control |
| --- | --- | --- | --- |
| Budget | Capacity 2 per kind, 3 kinds, amounts 0–3, 2 successful reservations | Public `BudgetLedger::reserve/release`, returned IDs, contents and totals | Overdraft |
| BudgetExtended | Same capacities, 4 successful reservations, release IDs 0–4 | Same public adapter, covering release followed by further allocation | Shared overdraft control |
| Report | 2 run IDs, 2 mutant IDs, 2 mutant identity sequences, event numbers 0–5 | Public `ReportSequence::validate/observe` errors with their exact fields | Finish while mutants remain active |
| Completion | 4 issued requests, 3 completion kinds, generic failure, attempted IDs 0–5; at most one cleanup with two reserved IDs | Internal fixture of production `RunState::allocate_id/register/accept_completion/retire_pending`; pending requests and their reservation lists, next ID, retired, compressed floor/gaps and outcomes | Accept a retired completion again |

Report covers run start/finish, mutant start/finish and a diagnostic as the
representative ordinary report event. Its model-derived replay compares public
validation outcomes, including the stored run ID, the previous event number, the
active mutant count, and the stored mutant sequence. `gappedStep` accepts gaps,
rejects an older event, and reports the original run ID for an event sent for a
different run after completion. `interleavedStep` checks that two active mutants
take priority over a repeated event sequence and exercises identity rejections
before and after a mutant finishes. The independent accepted-event
journal derives errors from the history and probes subsequent validation to
detect hidden state changes. Default builds also exercise rejected `observe` calls.
With contracts enabled, invalid consumer input goes through `validate`, because
`observe` intentionally asserts on invalid producer events.

### Completion ledger

Completion replay compares the internal ledger directly. `cleanupStep` delivers
a later completion first, rejects duplicate, missing and unexpected reservation
IDs while retaining the earlier cleanup request, then accepts the same IDs in
reverse order. The accepted retry closes the gap. The independent PBT oracle
derives the prefix from an uncompressed journal of pending, completed and
retired slots. It generates reservation lists with up to four entries, including
empty lists and full-width IDs. The fixture covers request registration and
acknowledgement in the ledger. Public phase transitions and actual resource
release have separate tests.

The [Lean cursor](../HoiminOracle/HoiminOracle/CompletionCursor.lean) advances
through consecutive out-of-order completions. The
[refinement proof](../HoiminOracle/HoiminOracle/CompletionRefinement.lean)
compares it with a journal that retains every slot. For any finite command
list, `history` proves equal replies and preservation of the representation.
`floor_exact` identifies the largest consumed prefix. `gap_exact` identifies
precisely the consumed IDs above it. Retirement advances the floor over
pending work while preserving a distinct retired response. The zero sentinel
is a duplicate. The [ledger model](../HoiminOracle/HoiminOracle/CompletionLedger.lean)
also proves that cleanup accepts exactly permutations of a duplicate-free
request. Generic failure consumes the request without a successful cleanup.

The model combines fresh allocation and registration in one step and
models budget, reset, output and cleanup requests. It assumes no callback
between allocation and registration. The floor compresses a consecutive
prefix. A single delayed response can hold back the prefix while many later
responses accumulate in the gap set.

The [Lean checker](../HoiminOracle/HoiminOracle/CompletionTrace.lean)
replays 144 transitions across the eight Quint histories. The
[Rust adapter](../../crates/hoimin-core/src/machine/quint_completion.rs)
also replays 11 Lean histories with 126 transitions. A synthetic prefix
places the next ID three allocations below `u64::MAX`. All six completion
orders exercise the final three IDs. Attempts to allocate `u64::MAX`
itself must fail without changing the ledger. Other cases cover retirement,
malformed reservations and multiple gaps. These finite checks exercise
the internal Rust methods. Scheduling, fairness and OS effects remain
outside this proof.

To regenerate the Lean corpus, replace `--check` with `--output`.

```sh
(cd formal/HoiminOracle && lake exe generate_completion -- --check-quint ../quint/traces)
(cd formal/HoiminOracle && lake exe generate_completion -- --check corpus/completion.jsonl)
(cd formal/HoiminOracle && lake exe generate_completion -- --sensitivity)
cargo test --locked -p hoimin-core --lib machine::quint_completion
```

## Zstandard execution report migration

`run` and executing `verify` accept an optional `--report-out PATH` in the
migration design. The path is relative to the invocation directory unless
absolute. Its parent must exist. The option requires a vacant destination
entry and rejects aliases of other caller-selected artifacts, including
metrics and session files and their reserved companion names. Reject a path
reserved by the plan or another protected execution input. Admission precedes
execution and artifact writes. Keep the invocation's private staging entries
out of discovery, fingerprint inputs and workspace copies. Any exclusion
inside the project uses those exact entries. `verify --dry-run` rejects the flag.
The output path is invocation state, independent of the plan, session and
execution fingerprints. A resumed run writes its own emitted stream to a
new archive. Publication never appends to an existing report.

Live stdout remains schema-versioned JSONL. Named output wraps those exact
bytes in a streaming Zstandard frame, with the encoder's effective window
limited to 8 MiB and the content checksum enabled. Serialize each stdout event
once and feed the same bytes to the encoder through bounded buffers. Keep
diagnostic records in stderr. A live output error follows the existing report
delivery error path and prevents publication. An archive-only error disables
the archive branch while stdout remains usable. The report schema, plan and
review JSON, SQLite session, metrics formats, internal spools and Quint ITF
JSON are independent of this storage envelope.

`ReportArchive` specifies the saved bytes accepted by `progress` and by
`review list/show/record --report`. Both decode Zstandard regular files and
apply the current JSONL validation and command-specific usability rules.
The encoder's `ExportSaved` state represents frame closure. Named publication
uses the additional `ReportPublication` checks. A valid stream can contain
multiple frames. Readers check the whole input through EOF, including decoder
errors, advertised content size or checksum when present, and the existing
file size snapshot check. A valid `run_finished` in a prefix cannot make a
broken or truncated stream usable. Frame rules follow the [Zstandard format
specification](https://www.rfc-editor.org/rfc/rfc8878.html#section-3.1.1).

Compressed inputs have three independent limits. The reader checks the stored
size of the opened file before starting the decoder. Each frame must request
at most an 8 MiB effective window before decoding starts, including later
frames and single-segment frames. The decoder counts bytes actually emitted
across all frames and rejects on the first byte beyond the limit, before that
byte reaches the JSONL parser. The reader uses bounded buffers for decoded
output and for skipping skippable frames, regardless of declared sizes. These
limits apply to duplicate confirmation reads too.

| Reader | Stored size limit | Total decoded size limit | Frame window limit |
| --- | --- | --- | --- |
| `review --report` with Zstandard | 64 MiB | 64 MiB | 8 MiB |
| `progress` with Zstandard | 256 MiB | 256 MiB | 8 MiB |

Progress compares exact decoded JSONL bytes for content duplicates and
preserves the same-path duplicate rule. A review reference uses the stored
file's bytes, so different Zstandard representations of the same JSONL have
distinct artifact identities.

The binary integration test saves a report from `verify` and encodes its
stdout again as two raw Zstandard frames. `progress` confirms that the two
files contain identical decoded bytes. The test records a review with each
file and reopens the review store with `review show`. Both revisions retain
the report's run ID and each stores the digest of its own compressed file.

```sh
cargo test --locked -p hoimin-cli --test report_archive progress_confirms_decoded_duplicates_and_review_records_stored_bytes
```

TLC checks the finite storage and reader transitions. One negative control
accepts the decoded prefix before verifying the input end. A simulated negative
control enters the decoder for a later frame whose requested window exceeds the
limit. Fixed traces include expansion across multiple frames and refusal of a
later frame before decoding. Tests calculate the window admission rule for
all 256 window descriptors. The model traces `0x68` at the limit and
`0x69` above it in a later frame. The model treats JSONL validation, byte
identities, and decoder outcomes as inputs. Tests cover both limits and byte
identity across encodings. The actual decoder's allocations and output
buffering require implementation tests.

```sh
formal/quint/node_modules/.bin/quint test formal/quint/report_archive_test.qnt \
  --main=ReportArchiveTest --backend=typescript --seed=1172 --max-samples=250
```

`ReportArchiveInput` specifies admission for files supplied to `progress` or
`review --report`, including files produced by hoimin and later reopened.
Open once and establish regular-file status from the obtained descriptor.
Opening a FIFO must not wait for a writer. Input symlinks may resolve to
regular files. The reader examines the leading bytes of the opened file. A
Zstandard data or skippable magic selects the compressed reader. Other bytes, including
plain JSONL, cause input rejection. The suffix and producer claim are advisory.
A compressed read failure is terminal. Probing, validation, and hashing refer
to the same open file, even if the path is replaced during the read.

The compressed reader allows at most 4,096 frames. Empty and skippable frames
count, even though they emit no JSONL. EOF spends no frame credit. An empty
Zstandard data frame satisfies the envelope's requirement for a data frame.
An archive containing that frame alone reaches decoder EOF, where JSONL
validation rejects the empty report. A skippable-only archive fails at the
envelope boundary.
Frames that require a dictionary fail. Input cannot trigger a dictionary lookup
on disk or over the network. These checks are additional to the byte and window
limits in `ReportArchive`. Each decoder iteration consumes input, emits output,
advances to the next charged frame, or terminates. A request for more input
must obtain new bytes within the stored-byte budget or resolve EOF before
calling the decoder again.

An accepted report has passed format and content checks. A schema-conforming
report made elsewhere can still contain fabricated results. Neither a producer
claim nor the content hash proves who ran the tests. A workflow that requires
producer authenticity needs a separately trusted reference or signature.

TLC uses three frame credits to explore mixed frame sequences, exact fit, and
overflow. The Quint tests also check the production boundary at 4,096. The
negative control reopens a substituted path after probing and must violate the
file-binding invariant. The model abstracts decoder and JSONL validation as
inputs. The empty-report trace reaches clean decoder EOF and then fails JSONL
validation. A malformed header after decoded bytes can fail the archive read.
A malformed JSONL line can also stop parsing before the reader inspects a
later frame.

The report reader requires named JSON fields inside executed and reused
outcomes, baseline and mutant output references, and elapsed durations.
Unit variants such as `complete` and `Timeout` use strings. Variants with
payloads such as `Exit` use single-tag objects. Lean proves these
representation requirements, and 72 generated cases exercise the Rust
decoder. Quint checks that a malformed payload terminates validation even
after earlier objects have been accepted. Its negative controls reproduce
the previous acceptance of positional arrays and object spellings of
unit variants.
[Lean model](../HoiminOracle/HoiminOracle/ReportPayloadShapeModel.lean) ·
[Quint model](report_payload_shape.qnt) ·
[Rust replay](../../crates/hoimin-core/tests/mutation_outcome.rs).

[The Lean frame model](../HoiminOracle/HoiminOracle/ReportArchiveFrameModel.lean)
proves the frame bound for arbitrary event sequences and the precedence of
frame exhaustion over header inspection. It also proves that terminal states
absorb later events and only EOF can complete an active read. Refusing an
oversized window preserves the already decoded prefix. The model abstracts
each successfully decoded frame to its output size.

The Lean header model computes the effective window from the descriptor
or, for single-segment frames, from the declared content size. It proves
that the ordinary window descriptor fits the 8 MiB limit exactly when it
is at most `0x68`. It also proves that the fields fit the 18-byte buffer,
including the magic number. Incomplete fields are rejected before the
dictionary and window checks. A nonzero dictionary ID is rejected before
checking the window. [Zstandard frame header](https://www.rfc-editor.org/rfc/rfc8878.html#section-3.1.1.1).

The generated corpus includes 352 header cases and 14 frame sequences. The
Rust test feeds the cases to the real archive reader and checks header
admission, the reported error, and the decoded prefix. The accepted ordinary
window descriptors decode a literal block through the same reader. Other
header cases exercise field widths, truncation, dictionaries, and the
single-segment limit. Sensitivity checks detect ignoring the window cap or
rejecting an exact fit, along with errors in frame counting and EOF handling.

```sh
(cd formal/HoiminOracle && lake exe generate_report_archive_frame -- --check corpus/report-archive-frame.jsonl)
(cd formal/HoiminOracle && lake exe generate_report_archive_frame -- --sensitivity)
cargo test --locked -p hoimin-cli --lib artifacts::report_archive::oracle_tests
```

[The Lean decoded-byte model](../HoiminOracle/HoiminOracle/ReportArchiveByteModel.lean)
tracks the per-file and optional aggregate credits. It proves that the
initial credit for each limit equals its remaining credit plus the bytes
forwarded over any sequence of reads. At zero credit, EOF succeeds, a decoder
error propagates, and an extra decoded byte is withheld. When both credits
are exhausted, the per-file diagnostic takes precedence.

The Rust oracle replays nine small fixtures through the real decoder. They
check exact EOF, one byte of excess, an empty output buffer, and an invalid
header following a frame that uses the last byte of credit. Each fixture
checks the result of every read and the remaining decoded credits. Stored
byte credits are covered by the stored-read model below.

```sh
(cd formal/HoiminOracle && lake exe generate_report_archive_byte -- --check corpus/report-archive-byte.jsonl)
(cd formal/HoiminOracle && lake exe generate_report_archive_byte -- --sensitivity)
```

`ReportStoredRead` models an aggregate allowance on top of the opened
descriptor's length check. At zero aggregate credit, the reader still tries
one byte. If the descriptor has also reached its length and the underlying
read returns a byte, the descriptor reports growth before updating the hash.
If the byte belongs to the original descriptor length, the reader hashes it
and returns the aggregate-limit error without forwarding it. A premature
underlying EOF preserves the shrink diagnostic. A true EOF spends no credit.

[The Lean stored-byte model](../HoiminOracle/HoiminOracle/ReportArchiveStoredModel.lean)
reuses the descriptor-length model. It proves that forwarded bytes reduce
aggregate credit by the same amount. A drain that stops at its first terminal
result can consume at most one byte beyond the descriptor length or its initial
aggregate credit. The proof permits retries after interrupted calls.
The Rust internal fixtures compare request size, physical reads, the digest,
forwarded bytes, remaining credit, and the typed diagnostic through the actual
reader. They script replies from the underlying descriptor and exclude same-length
rewrites and buffering by the decoder.

The archive reader also has a real-file test for the same-length rewrite
boundary. It reads the first frame, overwrites the file in place without
changing its length, and drains the open reader. The decoder reaches EOF
with one data frame from each version. The stored fingerprint describes
the bytes the reader actually consumed and differs from the fingerprint of
either version. The test orders the write between reads across the archive
reader's buffer boundary. This is a limitation of the descriptor-length
contract, which bounds consumption and detects length changes seen by its
reads.

A second `internal-fixture` replay extends the schedule through the progress
report decoder. Both complete versions pass when read independently. The first
buffer holds every event through the mutant results. A same-length in-place
rewrite supplies `run_finished` from the next buffer. With matching run IDs
and coherent counts and sequences, the decoder returns the original baseline
and the replacement summary. With a different run ID, the decoder returns
`RunIdMismatch`. Hoimin's normal report publisher installs a new destination
without replacing an existing file. This replay supplies the in-place rewrite
explicitly.

```sh
(cd formal/HoiminOracle && lake exe generate_report_archive_stored -- --check corpus/report-archive-stored.jsonl)
(cd formal/HoiminOracle && lake exe generate_report_archive_stored -- --sensitivity)
cargo test --locked -p hoimin-cli --lib artifacts::report_archive::stored_oracle_tests
cargo test --locked -p hoimin-cli --lib same_length_archive_rewrite_can_mix_frames_from_two_versions
cargo test --locked -p hoimin-cli --lib same_length_rewrite_respects_run_id_validation
```

`ReportJsonlBudget` specifies parser limits for reports read from compressed
inputs. It counts bytes per physical JSONL line, including whitespace and
opaque fields, up to but excluding LF. It admits each object or array opening
only within the nesting limit. Brackets inside strings contribute only to
line length. The reader checks these limits before forwarding the excess
byte or token to the parser. A final line can end at EOF.

Sequence validation charges each new candidate identity before insertion.
Each event that contributes retained state is conservatively charged its
full physical line size before retention. The limits on retained bytes and
identities both apply, including identities whose results have finished.
An input that exceeds any parser limit is rejected. A report is available
only after complete JSONL validation and successful archive EOF checks.

`ProgressReadBudget` specifies command-wide consumption by required archive
reads and by optional duplicate confirmation. Check the input count before
opening files or allocating per-input result state.
Each budget independently counts stored bytes, decoded bytes, and attempts.
An attempt is charged before starting its work. A duplicate comparison
charges both streams to the optional budget. Attempts and bytes consumed by
failed comparisons remain charged.
Nonterminal reads and forwarding to the parser stay within the remaining
budgets. Any extra byte needed to distinguish EOF from excess is a bounded
probe and is never forwarded.

Exhausting the required budget fails the command before comparison results
are published. Exhausting the optional budget ends further duplicate
comparisons in the command. The current comparison remains unconfirmed and
required processing continues. An incomplete comparison, a digest match alone,
or a read error never supplies byte-equality evidence. The existing same-path
diagnostic can be reported without an optional content comparison.

`ReportArchiveProfile` defines the initial numeric limits. Each reader admits
up to 16 MiB per physical line, depth 64, and 100,000 candidate identities per
report. The retained-byte limits are 128 MiB for progress and 64 MiB for
review. Progress admits at most 128 input paths and 2 GiB each of stored and
decoded required reads. Optional duplicate confirmation gets 64 pairs and
512 MiB each of stored and decoded reads across both streams. Progress retains
only the current and preceding decoded report needed for adjacent comparisons,
plus bounded per-input metadata and rendered details. Frame and parser
accounting also applies to the export readback. TLC explores small finite
budgets. Its scenarios cover
limits reached across inputs and continuation after optional exhaustion.
Negative controls bypass the nesting guard or let optional exhaustion abort
the required command. Logical retained bytes are an accounting rule. Real
allocations, decoder calls and tokenizer behavior require Rust tests.

The [report read probe](../../docs/development/performance/probes/report-read-matrix.py)
generates complete archives with `verify`. `progress` reads two or four
separate copies of each archive and confirms the decoded duplicates.
`review list` loads the associated plan and renders the candidate results.
The probe checks candidate counts, report usability and comparison results
after timing. It excludes input generation and discards one warmup per case.

The release build at `2b31b3b7` ran on macOS 27.2.1 arm64 with Rust 1.100.1.
The largest archive held 4,096 completed results in 376,829 stored bytes and
3,721,505 decoded bytes. Each row summarizes five samples. Wall time includes
process startup, JSON rendering and a one-millisecond completion polling
interval. CPU time and peak resident set size come from `wait4` for the CLI
process.

| Candidates per report | Command | Median wall (ms) | Median CPU (ms) | Highest RSS (MiB) |
| ---: | --- | ---: | ---: | ---: |
| 256 | `progress`, two copies | 11.5 | 9.8 | 8.0 |
| 256 | `progress`, four copies | 19.1 | 17.6 | 8.0 |
| 256 | `review list` | 10.1 | 7.9 | 7.9 |
| 1,024 | `progress`, two copies | 31.1 | 28.3 | 10.7 |
| 1,024 | `progress`, four copies | 58.1 | 55.1 | 10.8 |
| 1,024 | `review list` | 25.4 | 22.0 | 10.0 |
| 4,096 | `progress`, two copies | 109.0 | 105.8 | 22.1 |
| 4,096 | `progress`, four copies | 216.1 | 213.4 | 22.1 |
| 4,096 | `review list` | 82.7 | 79.2 | 19.2 |

```sh
cargo build --release --locked -p hoimin-cli --bin hoimin
python3 docs/development/performance/probes/report-read-matrix.py target/release/hoimin
```

The same probe's `--aggregate` mode generates a complete archive with 5,632
candidates and measures progress with 16 or 128 distinct copies. Each sample
checks every input and adjacent comparison. For duplicate warnings it computes
how many full comparisons fit the separate 512 MiB stored and decoded budgets
and the 64-attempt limit. A separate invocation passes 129 paths, beginning
with a missing file, to check that the input-count error takes precedence.

The same macOS release build produced an archive of 519,875 stored bytes and
5,119,641 decoded bytes. With 128 inputs, `progress` returned all 127 adjacent
comparisons in each trial. The optional decoded-byte budget allowed 52
duplicate confirmations, below the 64-attempt ceiling. The 129-path invocation
returned the input-count error with exit `2` and empty stdout.

| Input copies | Median wall (ms) | Median CPU (ms) | Highest RSS (MiB) | Duplicate confirmations |
| ---: | ---: | ---: | ---: | ---: |
| 16 | 1,174.8 | 1,172.4 | 29.1 | 15 |
| 128 | 8,819.2 | 8,812.8 | 29.3 | 52 |

```sh
python3 docs/development/performance/probes/report-read-matrix.py target/release/hoimin --aggregate
```

The `--required-byte-limits` mode checks the two 2 GiB required-read budgets
separately. It starts with a complete one-candidate report from `verify`.
One case adds a skippable frame to vary stored bytes. The other adds a blank
JSONL line and compresses it with `zstd` to vary decoded bytes. In each case,
both files pass the two-input control and the other byte counter stays below
its aggregate limit. The 128-input run at exactly 2 GiB returns all 127
comparisons. Adding one byte to the last input reports the corresponding byte
budget error and exits `2` with empty stdout.

These single observations used the same macOS release build. The probe repeats
the same path for the first 127 inputs so content confirmation does not
reread them.

| Required byte counter | Total | Wall (ms) | CPU (ms) | Peak RSS (MiB) |
| --- | --- | ---: | ---: | ---: |
| Stored | Exact limit | 1,166.3 | 1,131.9 | 7.1 |
| Stored | One byte over | 1,057.1 | 1,038.2 | 7.0 |
| Decoded | Exact limit | 1,813.2 | 1,808.2 | 9.4 |
| Decoded | One byte over | 1,745.8 | 1,731.6 | 9.3 |

```sh
python3 docs/development/performance/probes/report-read-matrix.py target/release/hoimin --required-byte-limits
```

The `--candidate-limit` mode takes candidate descriptors and IDs from `plan`
and uses a one-candidate `verify` run as the event template. It synthesizes
matching start and finish events for each candidate. Both reports stay below
the 128 MiB progress retained-byte budget even before excluding line endings.
`progress` compares all 100,000 candidates from the exact-fit archive. Adding
one candidate yields the candidate identity limit error with exit `2` and
empty stdout. `review list` rejects the exact-fit archive at its 64 MiB decoded
byte limit and leaves the review store absent.

| Candidate count in final input | Decoded bytes | Wall (ms) | CPU (ms) | Peak RSS (MiB) |
| ---: | ---: | ---: | ---: | ---: |
| 100,000 | 91,602,955 | 2,327.8 | 2,321.2 | 184.2 |
| 100,001 | 91,603,876 | 2,175.6 | 2,171.2 | 148.3 |

The table records one observation per case on the same macOS release build.
Both commands read the 100,000-candidate archive as the first input.

```sh
python3 docs/development/performance/probes/report-read-matrix.py target/release/hoimin --candidate-limit
```

The `--file-byte-limits` mode applies the same padding methods to a single
archive. It varies one counter at a time. An exact fit produces one survivor
in `review list` or one compared candidate in `progress`. One extra byte
produces the corresponding per-file limit error with exit `2` and empty
stdout. `review list` leaves the review store absent in both cases.

These single observations used the same macOS release build. The `progress`
commands also read a small control archive with different decoded bytes.

| Reader | Byte counter | Total | Wall (ms) | CPU (ms) | Peak RSS (MiB) |
| --- | --- | --- | ---: | ---: | ---: |
| `review list` | Stored | 64 MiB | 43.0 | 40.0 | 6.9 |
| `review list` | Stored | 64 MiB + 1 byte | 6.2 | 4.0 | 6.1 |
| `review list` | Decoded | 64 MiB | 31.4 | 29.0 | 9.1 |
| `review list` | Decoded | 64 MiB + 1 byte | 33.6 | 31.4 | 9.0 |
| `progress` | Stored | 256 MiB | 182.0 | 158.8 | 6.6 |
| `progress` | Stored | 256 MiB + 1 byte | 6.2 | 3.8 | 6.5 |
| `progress` | Decoded | 256 MiB | 199.1 | 196.0 | 8.8 |
| `progress` | Decoded | 256 MiB + 1 byte | 220.8 | 218.0 | 8.8 |

```sh
python3 docs/development/performance/probes/report-read-matrix.py target/release/hoimin --file-byte-limits
```

The `--jsonl-byte-limits` mode adds indentation to the events of a complete
four-candidate report from `verify`. Both readers accept a 16 MiB first line
and return the four candidate results. Adding one byte to that line returns
the JSONL line byte limit error. For the `progress` retained-byte check, the
probe spreads indentation across the retained event lines. Each line stays
below its own limit. The 128 MiB total is accepted, and one extra byte returns
the retained report byte limit error. Each refusal exits `2` with empty stdout.

These single observations used the same macOS release build. Sizes exclude
line terminators. The `progress` commands read the original report as the
first input.

| Reader | JSONL boundary | Total | Wall (ms) | CPU (ms) | Peak RSS (MiB) |
| --- | --- | --- | ---: | ---: | ---: |
| `progress` | Physical line | 16 MiB | 18.8 | 15.8 | 9.0 |
| `progress` | Physical line | 16 MiB + 1 byte | 21.3 | 18.2 | 8.9 |
| `review list` | Physical line | 16 MiB | 12.6 | 9.5 | 9.3 |
| `review list` | Physical line | 16 MiB + 1 byte | 13.8 | 11.7 | 8.9 |
| `progress` | Retained event bytes | 128 MiB | 105.1 | 102.5 | 9.0 |
| `progress` | Retained event bytes | 128 MiB + 1 byte | 111.9 | 110.1 | 9.0 |

```sh
python3 docs/development/performance/probes/report-read-matrix.py target/release/hoimin --jsonl-byte-limits
```

`ReportUse` specifies how `progress` and all `review --report` routes consume
the checks above. Admission, decoding, resource limits, JSONL validation, and
end of input each contribute a successful check for the same command-local
read and opened file. The reader issues these observations internally.
Evidence for a different read cannot qualify a report,
even if the file descriptor is reused. The report is handed to a consumer
only after all checks succeed. A failure on either input of the modeled
progress pair prevents publication. The comparison model covers one pair of
reports and uses the command-wide publication rule from `ProgressReadBudget`.

Review authorizes effects only after checking the qualified report against
the caller's plan, including a complete run with a passing baseline and the
existing candidate descriptor checks. This authorization belongs to that
report and the exact plan. Plans for the same project can have different
candidate sets. Compare the report's project claim as a path value with the
canonical project root or the spelling from the selected plan. Interpret
relative spellings against the invocation directory and normalize path
components lexically without resolving symlinks or collapsing `..`. All
filesystem traversal uses the project root and candidate paths authorized by
the plan. Rejecting the report or plan compatibility leaves the review store
untouched. List and show publish a view. Record additionally requires the
selected candidate to occur in the report, the current plan source to match,
and the existing store revision checks to pass.

A committed report reference hashes the complete stored byte sequence from
the read that qualified the report. The path labels that input. Anyone opening
it later must check the bytes again, since the path can name a different file
after that read.

Report consumers keep recorded replacement text and test arguments as data.
Even a report that passed every check and matched the review plan cannot
authorize applying a mutation or launching a process. The separate `verify`
command takes a trusted local plan chosen for execution, reanalyzes the
selected sources, and compares full candidate descriptors. Its test command
comes from the trusted plan. The report-consumer model checks the separation
of these authorities. It makes no claim about isolation of independently
authorized Python and test processes.

For optional content-duplicate confirmation, both rereads must finish their
end checks within budget, match one another exactly in decoded JSONL bytes,
and each match its own initially validated decoded content. Two changed files
that happen to match each other leave the original pair unconfirmed. A
failed reread, a matching prefix, and budget exhaustion also leave the pair
unconfirmed. The same-path diagnostic is independent of this content check.
The model uses abstract byte identities. Recomputing a digest to bind a
reread to its first read relies on the digest's collision resistance. The
model preserves the identities of the bytes actually consumed. Its guarantee
does not extend to an atomic filesystem snapshot during concurrent in-place
edits or to authentication of the report producer.

The Rust `internal-fixture` replay runs the progress command with two
identical complete reports, then overwrites both with the same incomplete
report just before the optional reopen. The duplicate warning is absent and
the progress JSON is byte-for-byte equal to the result from the unchanged
inputs. A fresh invocation sees the incomplete replacements and confirms
them as identical. The replay uses actual compressed files and orders only
the overwrite.

```sh
cargo test --locked -p hoimin-cli --lib changed_duplicate_rereads_preserve_progress_comparisons
```

TLC checks the consumer transitions. One negative control hands a report
off before end-of-input validation. A second confirms substituted rereads
by checking equality alone. Fixed histories cover both successful and refused
review authorization, matching decoded bytes, and changed reread content.
An additional test grants execution authority to a verified report as a
negative control and detects the resulting violation.

`ExecutionAuthority` specifies the complementary execution contract. A caller
selecting local execution supplies the trust assumption. For `run`, it covers
the project, test command and execution settings provided in the invocation.
For `verify` and `reduce`, it additionally covers the exact saved plan selected
for execution. The approval in the model represents this caller choice. Its
source is the invocation, independent of artifact contents, producer claims,
matching reports, and checksums. It describes the caller's precondition for
using the command.

| Route | Source of settings and candidate data | Execution allowed |
| --- | --- | --- |
| `progress`, `review --report` | Report checked as data | No test process or patch |
| `verify --dry-run` | Caller-selected saved plan and project checked for preview | No test process or patch |
| `run` | Caller settings and locally discovered candidates | After invocation admission |
| `verify`, `reduce` | Caller-selected saved plan and locally checked candidates | After plan preflight |

The model requires the caller choice before entering project preflight. A
successful preflight requires the current source and fingerprint inputs to
match and checks each selected candidate against the locally rediscovered full
descriptor.
An unchanged candidate ID cannot substitute for that comparison. The selected
settings stay bound to baseline and mutant launches. Mutation application uses
the analyzer result and requires the worker target still to match. The model
covers the shared authorization and selected mutation boundary for `reduce`.
Its test-reduction transitions are specified separately.

TLC checks that a readable report, a plan opened for review, and a preview
cannot obtain an execution permit. It also checks that issued effects use the
authorized settings and candidate. Separate negative controls treat a report
as a plan and accept a changed descriptor by candidate ID alone. Project and
test trust remain caller premises. The finite model abstracts source checks,
candidate derivation and operating-system effects, including process isolation.

`ReportPublication` specifies named compressed output requested from `run` or
`verify`. The writer pins the caller-selected destination directory and
exclusively creates the staged file in a private staging directory on the same
filesystem. It finishes the Zstandard frame, flushes and syncs the staged file,
and checks that exact file with the same-version `progress` per-file reader.
The decoded JSONL must match the emitted report bytes and include the final
event. The writer can compare byte counts and streaming BLAKE3 digests from
serialization and readback, with the same collision-resistance assumption as
duplicate confirmation. The guarantee covers input validation for one file.
`review` retains its own usability rules and `progress` retains its command-wide
budget for a collection of inputs. A structurally valid report can record an
incomplete run and still be saved.

The `differentDecodedBytesCannotPublishTest` model case supplies successful
report validation for bytes that differ from the delivered stream. The Rust
`internal-fixture` replay gives the actual encoder and stdout digest inputs
different trailing whitespace of the same length. The staged JSONL passes
the report parser, then readback rejects the digest mismatch, leaves the
destination vacant, and removes the stage. With matching bytes the same writer
publishes an archive that decodes to the delivered stream.

```sh
formal/quint/node_modules/.bin/quint test formal/quint/report_publication_test.qnt \
  --main=ReportPublicationTest --backend=typescript --seed=1172 --max-samples=250
cargo test --locked -p hoimin-cli --lib report::archive::tests::readback_requires_exact_stdout_bytes
```

`ReportStagingBudget` specifies admission of writes to the private archive.
The encoder counts JSONL bytes before accepting them. Before each write,
including frame headers and final encoder output, the writer reserves the
compressed bytes against the reader's per-file stored size limit, the shared
`--max-workspace-size` ledger, and `--min-free-space` on the destination
filesystem. The staged file contributes to the run-owned total even when its
parent is outside the workspace. The ledger also includes pending writes on
that filesystem. A missing measurement refuses the write. The file admission
check and the space observation describe hoimin's cooperative reservations.
Other processes can still change free space before the write completes.

After a partial write, the writer releases unused reservation bytes and
accounts for the bytes actually stored. Cancellation retains the reservation
until the write settles. Failed staging stays charged until deletion is
confirmed. Frame closure waits for all writes to settle. Publication transfers
the staged bytes to the caller's ownership without crediting them as
reclaimed filesystem space. The staging model takes that confirmation from
the publication model.

The Rust `internal-fixture` replay measures a complete frame with the real
encoder, then repeats the write with a competing reservation after flushing the
report body. When the footer brings the planned total exactly to the owned
limit, frame closure reports `OwnedWorkspaceLimit`. The writer leaves the
destination vacant, skips readback and removes the partial archive. With one
byte less reserved by the competitor, the final archive decodes to the full
report. Both outcomes release the staged charge while the competing reservation
remains active.

```sh
cargo test --locked -p hoimin-cli --lib frame_footer_must_fit_the_remaining_owned_capacity
```

Publication is one atomic operation that refuses an occupied destination.
An entry present at the start or created concurrently retains its identity.
A readback result for a different staged file grants no publication authority.
Writing, frame closure, sync, readback and definite installation failures
leave the final name untouched. Use an exclusive install of the verified
staged file using the pinned directories. Each native install attempt needs
its own stop check, including a fallback from exclusive rename to a hard link.
The hard link publishes the same file. Failure to remove the staging alias
produces a cleanup diagnostic and preserves the successful installation.
It also preserves the transfer of byte accounting. Cleanup touches only the
private staging entries still owned by this writer. A process exit can leave
private staging behind. File sync and atomic installation cover ordinary
completion and error behavior. Power-loss durability of the directory entry
requires separate guarantees.

The Rust `internal-fixture` replay on macOS and Linux makes the exclusive
rename return `ENOSYS` and exercises the real hard-link fallback. It checks
the published and staging entries refer to the same file, then injects a
single unlink failure. A new reservation can use the released owned capacity
while the staging alias remains. In the competing-destination case, the same
unlink failure leaves the unpublished bytes charged. A successful cleanup
retry removes the staging entry and admits the reservation in that case too.

The stop replay orders the stop after the rename has been admitted and before
the rename returns `ENOSYS`, `EINVAL`, or `EOPNOTSUPP`. At the stop the first
attempt is still unconfirmed. After the rename returns, the worker clears
that admission and the hard-link admission returns a timeout. The worker
removes the stage and leaves the final name vacant in all three cases.

```sh
cargo test --locked -p hoimin-cli --lib failed_stage_unlink_keeps_only_unpublished_bytes_charged
cargo test --locked -p hoimin-cli --lib stopping_after_rename_admission_prevents_link_fallback
```

Successful publication preserves the run's exit status. A requested save
failure is an infrastructure error with exit `2`, except that interruption
uses `130` and a save deadline uses `4` if the run had no infrastructure error.
An archive-only failure after execution begins stops archive output and records
a separate structured archive diagnostic on stderr. Ordinary run controls
govern remaining tests. The live `run_finished` carries the run outcome, so a
successful test run can report `0` there while the command returns `2` for the
failed requested archive. The command waits for the run outcome before
returning. This contract applies to named output managed by hoimin. An external
writer of the stdout stream owns its own file publication.

The binary integration test gives `hoimin run` a test command whose comments
make the serialized report large enough to reach its workspace limit during
frame closure. With `--report-out`, the command exits `2` and emits
`report.archive.save_failed` on stderr. Stdout still ends with a complete
`run_finished` reporting exit `0`, and neither the requested file nor the
staging directory survives. The same test command with stdout output alone
exits `0`.

The Unix integration case uses a larger command argument so the encoder
attempts a write during `run_started`. The baseline observes an empty staged
file. The run still executes the mutant, counts it as killed and ends stdout
with a complete report and exit `0`. The command exits `2` with a `write`
phase diagnostic on stderr and removes the stage.

```sh
cargo test --locked -p hoimin-cli --test report_archive footer_capacity_failure_preserves_the_live_run_summary
cargo test --locked -p hoimin-cli --test report_archive archive_write_failure_at_run_start_keeps_running_tests
```

The session integration test runs one of two mutants with a mutant-count
limit, then resumes with room for both. If a competing destination blocks
the first archive, the command exits `2` while its run summary reports the
incomplete run with exit `4`. SQLite retains the completed mutant result.
The resumed invocation uses the same run ID, executes only the remaining
mutant after its baseline, and stores both results in the same session run.
The resumed archive decodes to that invocation's full stdout.

```sh
cargo test --locked -p hoimin-cli --test report_archive resume_saves_the_invocations_complete_emitted_stream
```

`ReportExport` joins the staging ledger and the named publication model. Final
encoder output needs a reservation and successful settlement before the
archive can be sealed. Sync, readback and installation own the staged file
while their blocking operations are in flight. A stop before installation
admission prevents any later installation. A late sync or readback result
cannot authorize work after that stop. The worker holds the stage until the
operation settles.

The Rust `internal-fixture` replay uses the staged file and orders the stop
after read admission and before the actual read. When it stops on the first
read, the next read fails with a timeout. When it stops on the EOF probe,
readback completes and the installation admission check returns the timeout.
Both cases retain the stage during the read and remove it when the writer
returns. A separate paused-clock test checks the exact installation deadline.

```sh
formal/quint/node_modules/.bin/quint test formal/quint/report_export_test.qnt \
  --main=ReportExportTest --backend=typescript --seed=1172 --max-samples=250
cargo test --locked -p hoimin-cli --lib report::archive::tests
```

An already admitted installation can complete after the wait cutoff. If the
command reaches that cutoff without a receipt, it returns exit `2`, or `130`
on interruption, and reports the installation as unconfirmed. While the
installation call is still pending, the worker retains the stage charge.
After a successful hard link the worker releases the charge before it
tries to unlink the private name. The waiter can still lack a receipt
[during that unlink](#archive-cleanup-after-installation).
A definite rejection permits staging cleanup. The command never removes a
destination that may have been installed, and a retry with the same path
still requires that path to be vacant.

The Rust `internal-fixture` replay pauses the blocking worker after installation
admission and advances the waiter's clock to its cutoff. The production waiter
returns `report.archive.install_unconfirmed` with exit `2`, or `130` with an
interruption, while the stage is still present. Releasing the worker publishes
the validated bytes when the destination remains vacant. If another file takes
the destination before the worker resumes, installation fails and preserves
that file. In both cases, the worker cleans up the stage and a subsequent
attempt to open the occupied destination fails.

The replay also requests a new write reservation just below the owned-workspace
limit. While the installation call is paused, admission rejects the request and
reports the exact staged file length in the planned total. Once installation
and cleanup settle, the same reservation is admitted, including when a
competing file caused installation to fail.

```sh
cargo test --locked -p hoimin-cli --lib an_unconfirmed_archive_installation_can_settle_after_cutoff
```

For archive failures after the run starts, stderr uses the existing
`diagnostic` record with codes `report.archive.save_failed`,
`report.archive.install_unconfirmed` and `report.archive.cleanup_failed` for
the corresponding outcomes. The message describes the phase and reason.
These records use the existing stderr delivery deadline and carry no
untrusted report payloads. Admission errors before the run starts follow
normal CLI error handling.

TLC checks both readability and preservation of occupied destinations. One
negative control publishes after sync and before readback. Another overwrites
a late destination entry. Fixed traces cover incomplete-run publication,
readback rejection, the destination race and a run continuing after a save
failure. Staging traces cover a full destination filesystem and an interrupted
partial write. The composed model covers footer refusal, an interruption
during readback, and installation confirmed after the cutoff. Negative
controls also substitute the wrong filesystem sample, rewrite the live
summary with the save error, and release the stage charge while installation
is still pending.

### Implementation acceptance

| Contract | Model evidence | Rust acceptance |
| --- | --- | --- |
| Saved bytes are Zstandard containing current JSONL. | `ReportArchive`, `ReportArchiveInput` | Cover plain-file rejection, concatenated frames, checksum and size mismatch, full EOF, regular-file admission, and path replacement after opening. Use actual decoder bytes. |
| Reader work is bounded before allocation or retention. | `ReportArchiveProfile`, `ReportArchive`, `ReportArchiveInput`, `ReportJsonlBudget`, `ProgressReadBudget` | Check limits at exact fit and one unit over. Measure actual memory and CPU on large valid producer reports and bounded malformed inputs. Cover later or single-segment large windows, expansion, frame count, and parser limits. Check optional exhaustion still permits required results. |
| Report data grants no execution authority. | `ReportUse`, `ExecutionAuthority` | Exercise progress and all review routes with report-provided paths, replacements and recorded arguments. Check that reads use only the selected plan's source boundary, and that rejected reports produce no review revision. Check verify and reduce use the selected trusted plan and locally verified descriptors. |
| A named archive is a readable copy of the stdout stream. | `ReportPublication`, `ReportStagingBudget`, `ReportExport` | Compare stdout and the decoded result byte-for-byte for run, resume and verify. Exercise a destination inside the project and protected artifact conflicts. Replay archive-only failures, stdout errors, partial writes, stop during readback or install, alias cleanup failure and a competing destination. Check the exit, stderr diagnostic, output file and ledger together. |

In the same rollout, update CLI help, the usage and compatibility guides
and command examples in the hoimin skill. Examples that feed a saved report
to progress or review use named Zstandard output.

```sh
hoimin verify plan.json --top 100 --report-out before.jsonl.zst
hoimin verify plan.json --top 100 --report-out after.jsonl.zst
hoimin progress before.jsonl.zst after.jsonl.zst
```

Document the plain JSONL input cutover, the difference between a valid report
and trustworthy results, and the requirement to choose trusted projects,
tests and plans for execution. The models check finite histories. The Rust
acceptance checks establish correspondence with the codec, filesystem and
CLI before shipping the migration.

`report_archive_connect.qnt` projects `ReportArchive` outcomes onto calls
to the public Rust progress reader. The driver materializes each selected
fixture as a file and checks its result against the generated trace. The
schedules exercise concatenated frames, a damaged tail and a later oversized
window. Generated seeds also sample the other fixture classes. A skipped
reader call is a negative control. Run the bridge with
`python tools/verify_quint_connect.py`.

## Cleanup and ownership extension

The cleanup and ownership extension adds five finite configurations to the four above:

| Model | Finite scope | Implementation correspondence |
| --- | --- | --- |
| DiskLifecycle | Both owned roots, up to one dispatch, all drain/report success or failure and cleanup outcomes | Public `DiskLifecycle::apply/snapshot/may_finish/safety_succeeded` |
| DiskExecutionOnly | Execution root only; failures may retain it while still reaching finish | Same public adapter |
| DiskNoRoots | No owned roots; attempted cleanup of unowned roots is rejected | Same public adapter |
| Finalization | Inner/outer drains, joined/failed/unjoined measurement, cleanup admission/results, one-shot free-space query for two filesystem keys | CLI `ExecutionFinalization` methods, per-key free-space lookup and summary projection, internal fixture |
| Ownership | Two actors/two run IDs and independent file handles | Real `RunOwnership::acquire` and handle drop using native OS locks |

The disk model initially allowed two dispatches but hit the outer 20-second limit;
that run is not counted as success. The finite workload uses one dispatch, while
PBT/fuzz checks longer histories and arbitrary u64 observation values. The public
adapter compares admission, the complete primary failure, and ordered diagnostics
against generated expectations. `processEvidenceStep` keeps a measurement failure
primary when the process drain fails and delivery cleanup is deferred.
`cleanupDiagnosticStep` records identical failures from two roots once and then
records a measurement stop. `cleanStep` submits a late measurement failure after
finish and checks that the terminal snapshot is preserved. PBT extends these checks
to longer histories and verifies cleanup and finish prerequisites.

Finalization checks that an unjoined measurement cannot be repaired by a later
joined success, a refused removal attempt remains terminal, failed joined readings
preserve prior evidence, and failed free-space queries do not retry or become zero.
The free-space model distinguishes a failed query, a successful empty query, and
readings indexed by filesystem key. `pairedAvailableStep` retains two distinct
readings after a second query request. `missingAvailableStep` retains a zero
reading for one key and absence for the other, even when a later request would
supply the missing key. Rust checks both keys and an unknown key after every step.
PBT varies key presence and full-width byte counts independently. The query
callback supplies synthetic readings and counts invocations.

Ownership PBT expands to four actors/three run IDs, and each step probes the real
OS lock with another independent open. I/O errors are infrastructure failures, not
successful detection of contention. Handles close before temporary directory
removal. These tests exercise descriptors on the current host; they do not prove
SQLite recovery, process-crash handling or all possible host failures.

The corpus through the cleanup and ownership extension contains 54 histories, including `cleanStep`/`deferredStep`
for disk, `cleanStep`/`refusedStep`/`unjoinedStep`/`availableStep` for finalization,
and `reacquireStep` for ownership. Six negative-control models check detection of
unsafe transitions. Every generated history participates in freshness checking.

```sh
cargo test --locked -p hoimin-core --test quint_disk --test disk_model
cargo test --locked -p hoimin-cli --lib shell::finalization::quint
cargo test --locked -p hoimin-cli --lib session::ownership::quint
```

## Startup janitor verification inventory

The startup path runs from `create_managed_shell_roots_controlled` in
`crates/hoimin-cli/src/shell.rs` through the controlled entry point and the
selection, claim, and removal functions in `crates/hoimin-cli/src/workspace/owned.rs`.
The janitor ledger converts observed outcomes to the report contract in
`crates/hoimin-core/src/report/janitor.rs`. The table records the coverage of
each boundary.

| Boundary | Model and implementation correspondence |
| --- | --- |
| Startup invocation, shared deadline, and report handoff | `janitor_startup.qnt` composes selection, cleanup, retry, report freeze, and shell publication. Rust replays deadline and cancellation boundaries |
| Candidate enumeration and cursor rotation | `janitor_selection.qnt` replays pages, deadlines, quotas, coordinator contention, cursor read errors, and directory enumeration errors with a fixed input listing per scan. `janitor_reclaim.qnt` checks selected roots at the cleanup handoff |
| Coordinator cursor publication and recovery | `janitor_cursor_recovery.qnt` checks both slot records, including conflicting equal generations and generation overflow. `janitor_selection.qnt` joins injected write and sync failures to cleanup reporting and the next page |
| Observed candidate identity and admission | `janitor_eligibility.qnt` covers name and directory validation, identity errors, coordinator contention, the Windows mutation barrier, and lease and marker policy |
| Startup recovery of staging and deleting roots | `janitor_namespace_recovery.qnt` covers individual roots and interrupted cleanup. A joined Rust replay checks mixed namespaces across two scans and a coordinator reopen |
| Claim and lease handoff | `janitor_claim.qnt` compares names, directory and lease identities, notification, and the held lease. Namespace recovery checks the consequence of an unlock failure before or after deletion |
| Bounded removal within a claimed root | `janitor_removal.qnt` replays traversal, limits, partial deletion, and replacement after Windows handle consumption. Lean's `CleanupCapabilityModel` checks retained authority across replacement |
| Pending rounds and finalization | `janitor_retry.qnt` checks FIFO, progress, and deadline. `janitor_reclaim.qnt` compares the real janitor's finished report after two deferred roots are retried |
| Outcome reporting | `janitor_reclaim.qnt` and `janitor_diagnostics.qnt` check ledger results and retained diagnostics. `janitor_startup.qnt` checks that the shell publishes the frozen startup report |

Existing host-specific tests remain part of the implementation evidence. Quint
models use small representative directories and explicit filesystem outcomes
so that the checks can run on each change.
The Windows runners exercised the mutation barrier, lease reacquisition,
pinned deletion handles, and startup report publication through those Rust replays.
[Windows CI run](https://github.com/HayaoSuzuki/hoimin/actions/runs/45932135570)

## Startup janitor lifecycle and publication

`janitor_startup.qnt` follows one startup with up to three observed matches
and two selected roots. The selector, ownership checks, and cleanup slices
supply bounded observations. The model follows each selected root from
uninspected through inspection and any deferred retry, then freezes the
finished report for shell publication.

The scheduled histories cover failed enumeration, a failed cursor write that
keeps the page, a cleanup deadline with an uninspected selection, and a
completed retry round with one unresolved root. The shell histories distinguish
successful publication from cancellation before janitor startup, cancellation
after cleanup, and expiry of the shared preparation deadline before handoff.
`publishAfterStopStep` must violate `Safety`. The checks exercise the shell
report both with clean execution cleanup and with a later recordless failure.

The Rust adapter compares the delivered counters, scan status, and typed
diagnostics with the real startup report. The cancellation and total-deadline
fixtures also check that the shell returns the matching stop and preserves the
directory evidence from the janitor phase it reached.

## Startup janitor reclaim evidence

`janitor_reclaim.qnt` models two selected roots from three matching directory
entry observations. Each transition represents one call to
`ReclaimLedger::{begin, hold, absent, removal}` in
`crates/hoimin-cli/src/workspace/owned/janitor.rs`. It follows inspection,
preservation, absence, and deletion acknowledgement. The scheduled histories
distinguish a failed deletion with partial progress from an acknowledged deletion
that also observes absence. Acknowledgement takes precedence over both absence
and an earlier failure classification. The summary checks the outcome partition,
acknowledged entry counts, and selection omissions.

The Rust adapter replays each bounded prefix through the real ledger and checks
its finished summary. A negative control drops the root deletion acknowledgement
and checks that the same history reports a state mismatch. Measurements and
filesystem results are injected as observations. The model covers the report
ledger boundary.

`selectedRootsStep` also runs the real selector and cleanup on three deleting
directories. One name stays behind the cursor. Of the two selected roots, the
first is removed in both scenarios. The second remains uninspected if time
expires, or becomes observed absent if it disappears after selection. The
replay compares these outcomes against the two corresponding prefixes of
the same model history. Update the model and regenerate its ITF fixtures
when the observable classification or summary contract changes.

`shellReportStep` is the ledger projection of the case that keeps the second
selected root as young. The mixed-namespace replay uses that projection for
the first scan. `janitor_startup.qnt` supplies the corresponding shell
publication and cancellation histories.

`deferredReportStep` replays the public janitor entry point with a three-entry
slice limit. The first root removes one payload in its initial slice and
finishes in the retry. The second is too deep for both slices and remains
unresolved with `CleanupIncomplete`. The comparison checks traversal and
removal counters, the final partition, and the surviving payload.

The registry runs these janitor checks with Quint simulation and checks the ITF
fixtures for freshness. `acknowledgementLostStep` suppresses the effect of an
acknowledged removal and must violate `Safety`.

```sh
cargo test --locked -p hoimin-cli --lib workspace::owned::janitor::quint_reclaim
cargo test --locked -p hoimin-cli --lib shell::tests::quint_startup_janitor
```

## Startup janitor diagnostic retention

`janitor_diagnostics.qnt` uses two remaining slots and up to six arrivals.
It selects the earliest issue details, fills the remaining slots with the
earliest normal details, and retains the arrival order across both classes.
`priorityStep` covers eviction of the most recently retained normal detail,
first by an issue that leaves one normal detail and then by an issue that
displaces that last normal detail. `issueOnlyStep` checks overflow when the
slots are already occupied by issues. Omission counts include evictions.
Truncation counts retain the evidence of an admitted detail that was shortened
and subsequently evicted. An input omitted at admission contributes only to
its omission count. `Safety` derives the total from each detail's admission
conditions at its arrival. `truncationLostStep` counts only shortened details
still retained and must produce a violation once a shortened detail is evicted.

The Rust adapter fills the other 254 slots with earlier issues and calls
`ReclaimLedger::detail` for each simulated arrival. It compares the retained
order, exact messages and all omission counts. An oversized UTF-8 message
exercises truncation across a character boundary. A negative control drops the
priority issue and detects the changed retained details. The two models use
simulated observations and keep filesystem operations outside the replay.
Update the model and its fixtures when detail priority, accounting, or
observable truncation semantics change.

```sh
cargo test --locked -p hoimin-cli --lib workspace::owned::janitor::quint_diagnostics
```

## Startup janitor deferred cleanup

`janitor_retry.qnt` starts with two roots deferred by initial cleanup and
models up to six visits. A round visits its starting queue in order, once per
root. A root is queued again only when its slice is deferred. A new round needs
at least one deferred slice that removed an entry. A completed or failed slice
does not count toward that condition. The deadline stops visits and preserves
the queue order for incomplete cleanup reporting.

`stalledStep` completes one root and defers the other without progress.
`progressStep` retries both roots in the following round, and `deadlineStep`
stops with an unvisited root ahead of the root deferred during that round.
`nextRoundDeadlineStep` allows the next round's entry check and expires before
its first visit, so the replay exercises both clock checks.
`stalledRetryStep` starts a new round despite the absence of progress and
must violate `Safety`.

The Rust replay invokes `retry_deferred` in
`crates/hoimin-cli/src/workspace/owned/janitor.rs`, the scheduler used by
`reclaim_abandoned_with_clock_and_selection` in `owned.rs`. It supplies slice
results and a monotonic deadline, then checks the sequence of calls and the
pending queue at exit. The bounded model represents clock observations and
cleanup results as inputs.

`filesystemProgressStep` drives `reclaim_removal` on two directories already
in the pending queue. Under a two-entry cap, one root first deletes its payload
and then completes. The other has a deeper payload and stalls in both rounds.
The replay checks the order, acknowledged removals, and the remaining tree.
On Windows, the fixture keeps the claimed root and lease handles across rounds.
Update the model and regenerate its ITF fixtures when the retry or stop
policy changes.

```sh
cargo test --locked -p hoimin-cli --lib workspace::owned::janitor::quint_retry
```

## Startup janitor candidate selection and cursor

`janitor_selection.qnt` assigns a lexical rank to each managed name and runs up
to three scans of stable listings. The small histories use four names. A scan
returns up to 256 sorted names strictly after the cursor, wrapping when there
are no names beyond it. Each published nonempty page stores its last name and
increases the generation. The model distinguishes enumeration EOF, page
selection, and cursor persistence.

`wrapStep` covers the exclusive cursor and wraparound. `emptyPageStep` checks
that an empty scan preserves an existing cursor and generation.
`eofDeadlineStep` expires as soon as enumeration completes, and
`persistDeadlineStep` expires after computing the page but before writing the
cursor. Both preserve the prior cursor and generation. The negative control
`prematureCursorStep` advances the cursor on the cancelled scan at EOF.
`persistFailureStep` injects an error before writing the inactive slot.
The selected page still reaches cleanup, the report records
`CursorPersistenceFailed`, and the following scan uses the previous cursor.
`tornPersistStep` leaves an invalid inactive slot and also uses the previous
cursor on reopening. `syncFailureStep` reports the same diagnostic but reopens
on a complete, readable new slot and selects the next page from it. The sync
error checks bytes visible after reopening under fault injection.
`capacityStep` checks a full page, one excess name, and an excess in the
wrapped bucket when the selected page contains only a single name.
`namespaceLimitStep` distinguishes 100,000 raw directory entries from
100,001 with no matching names. Its Rust replay reuses the existing native
namespace fixture for both observations.
`unavailableStep` holds the coordinator lock or injects a cursor read error.
Both outcomes leave the cursor and inspected-root count unchanged. The
startup report distinguishes coordinator contention from a selection failure
and records a diagnostic for the read error.
`startupStopsStep` contrasts an expired startup deadline with expiry after
the directory yields its first entry. Both stop before inspection. Only the
latter produces a selection diagnostic. `enumerationErrorStep` injects an
I/O failure at open or when reading the end of the listing. Already observed
matches remain in the report as omissions. No page or cursor is published.
`partialEnumerationStep` interrupts a scan after its first matching entry
while other names remain. The Rust replay injects the error based on the name
actually yielded by the directory iterator. The report retains that one
observation, and the following scan selects from the previous cursor.
`partialDeadlineStep` expires before the next read at the same boundary. It
retains the observation and records `SelectionDeadline`.

The Rust replay calls `select_reclaim_candidates_locked_until_with_hooks`
in `crates/hoimin-cli/src/workspace/owned.rs` on small temporary directories.
It compares returned pages and scan evidence, then reads the actual coordinator
slot and generation. It also checks that a deadline leaves the coordinator
file byte-for-byte intact. Update the model and its ITF fixtures when
candidate ordering or the cursor publication boundary changes.

```sh
cargo test --locked -p hoimin-cli --lib workspace::owned::janitor::quint_selection
```

## Startup janitor cursor recovery

`janitor_cursor_recovery.qnt` models two slots and up to eight operations.
Each valid slot contains a generation and cursor rank. A save writes the
inactive slot and preserves the current slot. Reopening chooses the highest
valid generation, uses slot zero for the initial identical pair, and rejects
both an entirely invalid file and a valid pair that disagrees at the same
generation. `conflictingGenerationStep` checks that the reader and coordinator
open both reject that conflicting pair without rewriting the file.
`overflowStep` starts with a readable maximum generation and checks that a
new save fails without modifying either slot.
After the newest digest is damaged, recovery
uses the preceding slot, and the next save increments that recovered generation.
`preferOlderStep` selects the older slot after a successful save and violates
`Safety`.

The Rust replay also joins `recoverStep` to the second page of the selection
model's `recoveredCursorStep`. The real selector uses the recovered cursor,
returns the expected page, and writes the expected replacement slot.

`interruptedWriteStep` covers a failure before writing, a partial write with
an invalid digest, and a complete write whose sync reports an error. The last
case records bytes visible on the next open under the injected fault. Survival
across actual power loss is outside the model.

The Rust replay uses `persist_coordinator_cursor`, `decode_coordinator_slot`,
and `ManagedRootCoordinator::open` from
`crates/hoimin-cli/src/workspace/owned.rs` on a temporary file. It injects
write and sync errors, checks each slot after every command, and reopens the
coordinator to check which record it uses. Update the model and regenerate
its fixtures when cursor write ordering or recovery semantics change.

```sh
cargo test --locked -p hoimin-cli --lib workspace::owned::janitor::quint_cursor_recovery
```

## Startup janitor reclaim eligibility

`janitor_eligibility.qnt` covers one active-name root. A missing or non-file
lease, a lock error, and a malformed lease marker each stop admission before
retention and readiness are considered. `leaseEvidenceStep` combines each
failure with both markers present to test diagnostic precedence.
An active lease, a retain marker, and a retain-inspection failure also stop
admission before cleanup readiness or heartbeat age is considered. Valid
cleanup-ready evidence permits reclamation. A mismatch or identity inspection
failure adds a diagnostic and falls back to heartbeat evidence. A matching
heartbeat is stale at the threshold, including equality.

`candidateStep` checks invalid names, failed directory open and identity
inspection, and coordinator contention using an otherwise reclaimable root.
`windowsCandidateStep` checks a named mutation event and an event-inspection
error. The Windows replay uses a separately held lease and event to distinguish
their precedence.

The scheduled histories exercise the precedence rules, the exact stale
boundary, and the ordered diagnostics on fallback. `retentionIgnoredStep`
permits reclamation despite a retain marker and must violate `Safety`.
The Rust replay drives `ManagedRunRoot::reclaim_abandoned_with_clock_and_selection`
in `crates/hoimin-cli/src/workspace/owned.rs`. Each observation uses one
temporary root with real markers and lease handles, a supplied clock reading,
and at most one injected I/O failure. The replay compares the root disposition,
the typed diagnostics, and whether the payload survives. Staging roots and
already-claimed roots have separate cleanup rules. Update the model and
regenerate its fixtures when reclaim eligibility or diagnostic precedence changes.

```sh
cargo test --locked -p hoimin-cli --lib workspace::owned::janitor::quint_eligibility
```

## Synchronous heap measurement

`requested_heap.qnt` interleaves one allocation and free on each of two
threads. The measured thread's live bytes, peak and allocation count must
match its own phase even when both allocations overlap. `processWideStep`
demonstrates how a test runner's allocation can change the result.

`HoiminOracle.RequestedHeap` proves that filtering out other threads before
accounting gives the same result for any event sequence. It models successful
requests and assumes the counters fit. The Rust probe in `selection_heap`
overlaps a 4 KiB request with a 1 MiB request on another thread. It checks
the exact local peak, requested bytes and call count. This probe applies to
synchronous operations. Process-wide measurements include worker allocations.
Update the model when changing which requests a measurement includes.

## Managed root lease

`managed_root_lease.qnt` models one Unix root, up to two managed children,
and exclusive transfer to cleanup. An inherited descriptor can stay open
after the last managed reference is dropped. The lease must protect every
managed holder and become available when the last one leaves. This assumes
normal destruction and successful unlock. `ManagedCloseOnly` leaves a stale
lock, while `earlyUnlockStep` exposes a live child.

`quint_managed_lease_release_order` replays both release orders with a
duplicate descriptor and probes the lock independently at each step.
`HoiminOracle.ManagedLease` proves the release rule for arbitrary reference
counts. Update both models before changing ownership or cleanup handoff.

## Startup janitor inspection lease

`janitor_inspection_lease.qnt` follows a Unix inspection lease when a child
process inherits the open file description. Preserving a root after a failed
inspection releases the lock explicitly so a later scan can retry while the
child is still alive. A successful claim passes the locked description to the
removal worker. Pending removal holds the lock within the scan while the lease
marker exists. If the scan abandons a claimed root with its lease still named,
it unlocks the lease and leaves the deleting name eligible for a later scan.
The model assumes a successful kernel unlock and treats removal of the lease
marker and root as one transition. The namespace recovery model covers the
remaining deleting name after marker removal. `closesWithoutUnlockStep` and
`JanitorClosesAbandonedRemoval` violate safety by preserving an inherited lock.

The Rust replays fork in isolated processes at an injected heartbeat metadata
error, a removal error, and the removal deadline. They check that the first
scan preserves the root and the next scan reclaims it while the child still
holds its copy of the descriptor. The native retry-order replay checks that a
competing lease opener remains blocked across pending slices with a named lease.
The `JanitorInspectionLease` section of `CleanupCapabilityModel` proves the
retry and lock handoff rules.

```sh
cargo test --locked -p hoimin-cli --lib heartbeat_metadata_error_cannot_establish_staleness
cargo test --locked -p hoimin-cli --lib abandoned_janitor_removal_lease
(cd formal/HoiminOracle && lake build '+HoiminOracle.CleanupCapabilityModel:o')
```

## Startup janitor staging and deleting recovery

`janitor_namespace_recovery.qnt` tests one interrupted root per observation.
Empty staging requires directory age at or beyond the stale threshold. Staging
with only a valid lease uses the lease creation time, and staging with a
heartbeat uses its modification time. Any payload entry prevents staging
admission. Deleting can resume immediately when empty or when it only
contains a valid lease. With additional entries it uses ordinary eligibility
and needs a stale heartbeat in the absence of a cleanup-ready marker.

The Rust replay creates these layouts under the real managed directory and
compares disposition, ordered diagnostics, acknowledged deletion counts, and
surviving entries. `claimFailureStep` distinguishes a failed staging rename
from a failed unlock after rename and an unlock failure after an empty root was
removed. The last case retains the acknowledgement and records a coordinator
diagnostic. `sliceFailureStep` covers a failed payload unlink and a deadline
after one acknowledged unlink. The restart check resumes the remaining
deleting directory after the injected fault or deadline clears.

The mixed-namespace replay joins the namespace and reclaim histories with
the real cursor. The first scan removes an empty deleting root and holds an
empty staging root just before the stale threshold. After reopening the
coordinator at that threshold, the cursor wraps. The second scan removes the
root left behind the previous page and the now-stale staging root.

Present markers are valid and no owner holds the lease. `ignoreStagingAgeStep`
must violate `Safety` by allowing removal of a young empty staging directory.

```sh
cargo test --locked -p hoimin-cli --lib workspace::owned::janitor::quint_namespace_recovery
```

## Startup janitor claim and lease handoff

`janitor_claim.qnt` models one admitted root before removal. A claim checks
the observed directory and lease identities, checks the marker, and publishes
the deleting name. The model covers an absent candidate, fallback to the
deleting name, identity and marker mismatches, cancellation, and rename failure.
Windows traces distinguish restoration after a failed rename from reacquisition
after the deleting name was published. A failure to reacquire leaves the
namespace move visible and does not grant a lease to the caller.

The Rust replay calls `claim_managed_child` under the coordinator lock, using
distinct files with the same marker bytes to test identity checks. It compares
the outcome, notification count, surviving paths, and whether a competing
handle can lock the expected lease. The Windows replay uses a second handle
that denies delete sharing to interrupt lease reopening. The coordinator is
available throughout and the model considers one occupied candidate name at a
time. `acceptWrongLeaseStep` must violate `Safety`.

```sh
cargo test --locked -p hoimin-cli --lib workspace::owned::janitor::quint_claim
```

## Startup janitor bounded tree removal

`janitor_removal.qnt` follows a single tree with one nested payload file, its
parent directory, and two root control markers. The model compares an
uninterrupted slice with a one-entry cap, an immediate stop, and stops after
acknowledged payload, branch, or heartbeat deletion. Cleanup removes the
nested entries before the control markers. Reopening a replaced name must
preserve both the parked original and the replacement. `removeLeaseEarlyStep`
must violate `Safety` by removing the lease while payload remains.

The Rust replay drives `remove_claimed_tree_slice_with_capabilities` against
the claimed name and its original identity. It checks the per-call and
cumulative removals, the cap when a slice examines one entry, and the actual
layout after every operation. The replacement scenario exercises reopening by
name. The native Windows replay also runs the limit and finalization histories
with pinned root and lease handles. `consumedReplacementStep` installs a
same-name replacement after the original root has been removed and supplies
the replacement's own identity. It must survive an attempt through the
consumed handle.

```sh
cargo test --locked -p hoimin-cli --lib workspace::owned::janitor::quint_removal
```

## SQLite persistence, resume selection and ownership

The SQLite extension adds three domains to the earlier configurations:

| Model | Finite scope | Implementation correspondence | Negative control |
| --- | --- | --- | --- |
| Session | One run, two mutants, all seven result statuses, owner release/reacquisition and completion | Public `SessionHandler::begin/persist/lookup/load/finish` on a real temporary SQLite database; `resume_policy` on recovered results | Replace a determinate result |
| SessionSelection | Two chronological runs, two fingerprints, budgets 1 and 2, complete/incomplete rows | Public handler outcomes, fresh-start reasons and stored rows after every close/reopen, including budget promotion | Choose the oldest eligible run |
| SessionOwnership | Two independent handles, one saved run, budgets 1 and 2 | Two `SessionHandler` instances on the same SQLite database using native locks, with public ownership probes and durable row comparison | Share ownership between handlers |

`Session.recoveryStep` saves a timeout, reopens and resumes the DB, replaces it
with a killed result, and rejects a later survived replacement. Selection's
`latestStep` and `fallbackStep` force multiple eligible rows and fallback past a
newer run whose budget is too large. `freshPriorityStep` starts with empty history,
finds a matching complete run, then prefers the budget-decrease reason once a
matching incomplete run with a larger budget exists. All five ordinary fresh
reasons participate in the safety invariant and in SQLite outcome comparison.

`SessionOwnership.handoffStep` starts with a saved timeout. It repeats the run's
creation, then acquires the run and rejects another handle's promotion request
while the run is owned. The failed promotion leaves the stored budget intact.
Reopening the first handle releases the lock. The second handle can then resume
and promote the budget, and a smaller request gets the budget-decrease reason.
The schedule exercises both incomplete and complete finish. The driver also
checks durable rows and looks up the saved timeout through each handle after
every operation. Interleavings occur between completed public calls.

The Rust driver compares operation outcomes, every stored result and run row,
and probes ownership and reuse with public lookups after every lifecycle step.
Rejected operations must preserve a complete logical snapshot of all five tables.
Separate tests inject an invalid diagnostic after an inconclusive result has been
removed inside a replacement transaction, then check rollback and recovered lookup.

Literal cases cover all 49 pairs of previous and replacement statuses. PBT adds
64 histories per property, up to 47 lifecycle commands, four runs, three
fingerprints and 19 loads, including budget byte boundaries and `usize::MAX`.
The driver treats unexpected error codes as failures; an operational DB failure
cannot satisfy an expected semantic rejection. SQLite I/O uses bounded PBT rather
than a per-input libFuzzer database initialization. Existing pure-state fuzz targets
remain in the bounded campaign.

```sh
cargo test --locked -p hoimin-cli --test quint_session
cargo test --locked -p hoimin-cli --test quint_session --all-features
```

A close/reopen is orderly handle release, not a simulated process crash or power
failure. The models assume valid rows, orderly ownership release and no concurrent
writers. `CandidateChanged` belongs to the selection/recheck race, which is
covered separately by the SQLite fault tests. Existing Lean session oracles and
native-lock tests continue separately.
See the [design](../../docs/development/work/quint-session-protocol/design.md),
[plan](../../docs/development/work/quint-session-protocol/plan.md), and
[review evidence](../../docs/development/work/quint-session-protocol/review.md).

## Public bootstrap stop protocol

The bootstrap-stop extension adds three configurations sharing one model:

| Configuration | Publicly reached entry | Scope |
| --- | --- | --- |
| StopEarly | Pending target resolution or preflight (each trace is replayed at both entries) | No workspace-copy reservation or session |
| StopCopy | Pending run-start output after preflight | Copy reservation and final verification |
| StopSession | Pending run-start output after session begin | Final-report acknowledgement must precede session finish |

Every entry is built with `RunState::new` and public `transition` calls. The
adapter never edits private fields. Stops include cancellation, deadline and disk
policy. Completions cover success, generic failure, output I/O failure, retired,
duplicate, unknown, wrong-kind and mismatched cleanup reservations. Public phase,
exit code, pending IDs, retired IDs, output sequence and terminal payloads are
compared with model expectations or an independent event journal.

The finite model allows two stop requests. PBT runs 256 histories of up to 127
commands, with arbitrary u64 disk readings, then eight successful acknowledgements
to check recovery progress under that explicit assumption. It preserves the first
disk reason, freezes stop causes during and after cleanup, and requires
session finish to follow the final-report acknowledgement.
`reserveEvidenceStep` keeps a zero free-space reading when a measurement error
arrives later. `measurementEvidenceStep` keeps the measurement error message when
a reserve notification follows. The Rust replay checks the emitted diagnostic
and the final report. `diagnosticEvidenceStep` verifies that later effect
failures add unique secondary diagnostics in arrival order. The
negative model deliberately violates the last ordering. `terminalStep` forces a
stop while the final report is pending; `finalFailureStep` forces the discovered
unacknowledged-start/final-output-failure regression.

`cleanupCancelStep` and `cleanupDiskStep` deliver a stop while the
diagnostic from a failed cleanup awaits acknowledgement. Rust had issued
a second cleanup on cancellation and replaced the pending diagnostic on a
disk stop. Both schedules now preserve the diagnostic, single cleanup
record, and exit status before completing the final report. The
`StopReopensCleanup` negative control enables the original stop behavior
and violates the post-cleanup invariant.

A discovered regression is fixed: after an unacknowledged run-start failure,
failure of the eventual final report terminates the protocol instead of issuing
a new run-start. The minimized PBT input is retained both as a regression and a
fuzz seed. Literal cases cover all four entries and three original stop causes.

`run_stop` uses the same public driver in libFuzzer. The first two bytes choose
entry and initial stop cause; subsequent commands occupy nine bytes (tag and
little-endian u64 disk observation), capped at 128. Each history ends with eight
successful acknowledgements. Generated corpus must remain separate from seeds:

```sh
cargo test --locked -p hoimin-core --test quint_stop --test stop_model
mkdir -p fuzz/corpus/run_stop
cargo +nightly-2026-12-27 fuzz run run_stop \
  fuzz/corpus/run_stop fuzz/seeds/run_stop -- \
  -max_total_time=30 -max_len=4096 -timeout=5 -rss_limit_mb=1024
```

Invalid completions consume a cloned input in the replay driver; retaining the
previous state after an error is a replay policy, not a claim about an error state
returned by `transition`. Auxiliary model flags are not private-state observations.
Active workers, subprocess shutdown, actual filesystem deletion and concurrent
session transactions remain outside this bootstrap protocol model.
See the [design](../../docs/development/work/quint-public-stop/design.md),
[plan](../../docs/development/work/quint-public-stop/plan.md), and
[review evidence](../../docs/development/work/quint-public-stop/review.md).

## Ordered candidate discovery

`OrderedDiscovery` starts with two idle workers awaiting a sequential spool
read. It requests IDs `[3, 1]`, accepts up to four discovery replies, and uses
ID `2` as an unselected candidate. Each sequential reply can only request
another sequential read. EOF rejects the first missing requested ID, or starts
indexed reads in request order. `orderedStep` discovers a duplicate, then
rejects an absent and a wrong indexed body before retrying both requests.
`missingStep` reaches EOF with an incomplete selection. The negative model
requests the first body in ascending ID order and violates `Safety`.

The Rust fixture uses public `RunState::with_selection` and `transition` and
ends at the missing-selection error or the handoff to two pending apply
requests. It compares pending read targets, apply order, and exact callback
errors. The fixture retains a clone of the input for corrected replies after
an identity error. Existing worker and stop tests cover execution after handoff.

`OrderedDrain` uses the same public setup and stops during discovery or an
indexed read. Its four schedules cover partial discovery, repeated stops
and retired reads, failure of an indexed read, and a trailing discovery
failure. Surviving candidates are reported once as `NotRun` in requested
order. Failed indexed bodies are skipped. Each history hands off to final
verification or the failure diagnostic after these reports. The negative
model tries to drain an undiscovered candidate.

```sh
cargo test --locked -p hoimin-core --test machine quint_ordered
```

### Candidate dispatch proofs and Rust replay

The [Lean dispatch model](../HoiminOracle/HoiminOracle/CandidateDispatch.lean)
uses the same discovery transitions for ordered selection and
[explicit streaming](#explicit-candidate-streaming). IDs are ranks in
the lexical order of their strings. Explicit selection reports the
lexically first missing ID. Top and sample report the first missing ID
in request order. Repeated requests keep their first position. The Rust
sample constructor requires nonempty, distinct IDs and matching provenance.

The [proofs](../HoiminOracle/HoiminOracle/CandidateDispatchProofs.lean)
cover arbitrary finite requests and input lists. Explicit dispatch follows
the first occurrence of each selected ID in the stream. Ordered dispatch
waits for EOF and complete discovery, then follows the requested order.
An absent or mismatched indexed body cannot advance the queue. In either
mode an ID is dispatched at most once. A complete schedule exists exactly
when all requested IDs occur in the input. The witness supplies matching
bodies, allows each explicit worker cycle to finish and assumes a free
worker for every indexed read. The model ends at ordered handoff.

The [interruption proofs](../HoiminOracle/HoiminOracle/CandidateDispatchDrain.lean)
cover discovery, indexed reads and pending apply requests. They assume
no apply has completed. Worker-owned bodies form the dispatched prefix.
The model puts that prefix first in the report order. The unloaded
suffix goes through indexed reads and start and finish acknowledgements.
Together the prefix, acknowledged suffix reports and pending IDs are
exactly the requested IDs seen so far, in request order, excluding failed
indexed loads. A sequential read failure preserves every known candidate.
A repeated stop can replace the read request while preserving the queue.
Each other modeled queue step decreases the remaining work. This argument
does not bound waiting time or the number of stops.

The Lean audit checks all 21 committed histories across the three models
(240 transitions), including scripted rejections. Eleven altered histories
test the checker against incorrect ordering, identity, admission and
reporting. The [generator](../HoiminOracle/HoiminOracle/Cli/CandidateDispatchAuditMain.lean)
also enumerates 14 plans with 232 states and 788 enabled edges. The
[Rust adapter](../../crates/hoimin-core/tests/machine/lean_dispatch.rs)
visits every state and edge with strings `m1`, `m10` and `m2`. It follows
every stream through four records for explicit and top selection, and
uses each valid nonempty duplicate-free ordered input for sample as well.

The public replay checks 12,701 dispatch transitions. From the eligible
prefixes it also checks 15,178 [interrupted schedules](../../crates/hoimin-core/tests/machine/lean_dispatch_drain.rs)
with a deadline or read failure and every combination of indexed body
failures. In 2,720 schedules at least one worker has a pending apply.
Rust checks both acknowledgements for those bodies without reloading
them and probes their retired apply IDs. It compares requests, errors,
acknowledged `NotRun` reports, summary counts and finalization effects.
The tests use one explicit worker and up to three ordered workers. They
provide finite evidence about Rust, and exclude stops after a successful
apply callback. Each error probe uses its own copy of the source state.

Run the following from the repository root. Replace `--check` with
`--output` to regenerate the corpus.

```sh
(cd formal/HoiminOracle && lake exe generate_candidate_dispatch -- --check-quint ../quint/traces)
(cd formal/HoiminOracle && lake exe generate_candidate_dispatch -- --check corpus/candidate-dispatch.jsonl)
(cd formal/HoiminOracle && lake exe generate_candidate_dispatch -- --sensitivity)
cargo test --locked -p hoimin-core --test machine lean_dispatch
cargo test --locked -p hoimin-core --test machine quint_explicit
cargo test --locked -p hoimin-core --test machine quint_ordered
```

## Resumed candidate lookup

`ResumeCandidate` starts with one pending lookup in a resumed session. The
finite input domain covers all seven stored statuses, an absent result, and
stored results with the wrong candidate identity. Killed and survived results
use synthetic start and finish outputs. Missing or inconclusive results hand
off to real apply work. Synthetic accounting commits at the finish acknowledgement.

The three cancellation schedules cover lookup, synthetic start, and synthetic
finish. They check rejection of the retired callback both before and after its
replacement is acknowledged. Cancellation during lookup produces `NotRun`.
Cancellation during a synthetic output preserves the reused outcome. The
negative model reruns a conclusive result and violates `Safety`.

`failedStartStep` and `failedFinishStep` inject a generic effect failure.
The replacement retains the reused outcome, and an acknowledgement for the
failed request is rejected as a duplicate. After the replacement finish is
acknowledged, the run emits the failure diagnostic, cleans up, then sends its
incomplete report and finishes the session. `reportIoStep` injects a report
write failure and reaches a terminal state after the diagnostic and cleanup,
with zero committed results and no final report or session finish request.
Each history injects at most one cancellation or output failure.

The [Lean model](../HoiminOracle/HoiminOracle/WorkerSettlementResume.lean)
uses the same worker journal and output transitions as the stream model.
The [proofs](../HoiminOracle/HoiminOracle/WorkerSettlementResumeProofs.lean)
relate every reachable journal to a single-candidate result lifecycle.
They also give exact reply counts when all subsequent requests succeed.

| Interruption | Pending lookup | Pending start | Pending finish | Last state |
| --- | ---: | ---: | ---: | --- |
| Cancellation | 2 | 2 | 1 | Next sequential read |
| Generic output failure | — | 6 | 5 | Finished with one count |
| Report write failure | — | 2 | 2 | Finished with zero counts |

The [stream correspondence proof](../HoiminOracle/HoiminOracle/WorkerSettlementResumeStream.lean)
starts with one worker and a nonempty, uncapped stream. The first candidate's
accepted lookup must match the planned row. Before any output failure,
each resume transition maps to a stream transition or leaves the stream
unchanged for a rejected callback. After cancellation, the next read begins
a suffix of `n` unread candidates. With successful replies, the stream
finishes in another `3 * n + 5` replies and retains the first candidate's
count and matching finish. The five final replies cover EOF, verification,
cleanup, reporting and session close.

The [trace checker](../HoiminOracle/HoiminOracle/WorkerSettlementResumeITF.lean)
replays 12 Quint histories with 62 transitions. Nine altered snapshots
test the checker. A separate corpus covers all 119 enabled state/input
pairs across 83 reachable Lean states. It keeps different timings of
the late callback, including after termination. A wrong identity leaves
the lookup pending, so the generator exercises each such loop once with
a matching retry. The model allows one late probe per interruption.

The [Rust replay](../../crates/hoimin-core/tests/machine/quint_resume.rs)
reaches lookup via public `transition` calls. It compares emitted effects,
exact errors and counters after each transition in the Quint histories and
the 66 generated histories (392 transitions). This covers one worker and
one loaded candidate. The SQLite models check durable content separately.

```sh
(cd formal/HoiminOracle && lake exe generate_worker_settlement -- --check-quint ../quint/traces)
(cd formal/HoiminOracle && lake exe generate_worker_settlement -- --check-resume corpus/worker-resume.jsonl)
(cd formal/HoiminOracle && lake exe generate_worker_settlement -- --sensitivity)
cargo test --locked -p hoimin-core --test machine quint_resume
```

## Baseline restoration

`BaselineRestoration` starts after a successful baseline with both the
baseline output and worker reset pending. The acknowledgements may arrive in
either order. A successful reset starts analysis for ordinary and explicit
ID selection. For top and sample selection it requests the remaining
budget. Both continuations are recorded in each snapshot. The negative
control incorrectly starts work on output acknowledgement.

The [restoration proof](../HoiminOracle/HoiminOracle/BaselineRestoration.lean)
establishes that reaching either continuation requires exactly one accepted
reset. Both acknowledgement orders reach the same state. The
[Lean checker](../HoiminOracle/HoiminOracle/BaselineRestorationITF.lean)
checks 14 histories with 216 transitions covering all 51 enabled state and
input pairs in 11 states. The
[Rust replay](../../crates/hoimin-core/tests/machine/quint_baseline.rs)
runs each history with all four selections. It checks worker and completion
mismatches, duplicate and retired IDs, cancellation, deadline and failure of
either request before reset. This model ends at handoff or finalization.

## Ordered verification budget

`VerifyBudgetGate` starts after restoration with one pending budget
observation. For 30 selections on one worker and a 17-second baseline,
the automatic timeout is 35 seconds and the threshold is 1050 seconds.
The ITF traces compare zero remaining time, exact equality and one
nanosecond on either side of the threshold. Converting 1050 seconds to
nanoseconds overflows TLC's integer range. For both the safety check and
the negative control, TLC uses 0, 1049, 1050 and 1051 seconds. This
preserves every comparison because the gate only tests order and equality.
A shortfall emits a warning and waits for its acknowledgement before
analysis. The warning preserves the successful exit status. Cancellation,
deadline, or failure while waiting sends the run to finalization. The
negative control warns at the exact threshold.

The [Lean model](../HoiminOracle/HoiminOracle/VerifyBudgetGate.lean)
uses the budget projection for each first observation. For positive jobs
and the production time units and maximum, `analysis_order` relates any
result satisfying the [projection equations](../HoiminOracle/HoiminOracle/TopBudgetRefinement.lean)
to the accepted inputs before analysis. A shortfall requires an observation
followed by a warning acknowledgement. Otherwise only the observation is
accepted. Rejected callbacks preserve the state, and no callback can
restart a stopped gate.
These results allow arbitrary finite histories and nanosecond observations.
They do not guarantee that a pending request eventually receives a reply.

The [Lean checker](../HoiminOracle/HoiminOracle/VerifyBudgetITF.lean)
and [Rust replay](../../crates/hoimin-core/tests/machine/quint_verify_budget.rs)
use the same four random and thirteen scripted ITF histories. After each
accepted input the scripts resend all four observations. A second reading
can cross the threshold without changing the first decision. Failure
completes the pending request, while cancellation and deadline retire it.

Lean checks each snapshot, reply and command, then requires every enabled
input at every visited state, including the last state of each history.
The 252 transitions cover 83 distinct state and input pairs across 16
reachable gate states. This count excludes the previous dispatch and reply
from the state. Coverage applies to the four readings and this fixture.
Rust checks the public effects, phase, warning fields, exit status and
callback errors. The replay does not prove the full Rust state machine.

### Baseline output pending during verification

The [combined model](../HoiminOracle/HoiminOracle/BudgetOverlap.lean)
starts with an ordered reset and keeps the baseline output ID separate
from the warning ID. A baseline acknowledgement preserves the budget
state. Failure of that output while waiting for a budget observation or
warning retires the outstanding budget request. Failure of the budget
request itself completes its own ID and retires any pending baseline output.

For arbitrary finite interleavings, `Overlap.analysis_order` proves that
the original warning rule still holds after projecting away baseline
acknowledgements. Each accepted input increases the rank by one. There
are at most three after reset, including the independent output. Rejected
inputs preserve the whole modeled state.

The [graph generator](../HoiminOracle/HoiminOracle/BudgetOverlapGraph.lean)
enumerates the same four durations from a reset-first start. Its 35 states
have 218 enabled transitions. Rust follows every order of accepted inputs,
including paths that converge on one state. It checks rejected callbacks
once per prefix for a total of 306 transitions per selection (top and
sample). Analysis and finalization are boundaries for new work. The graph
still checks outstanding acknowledgements and retries there.

The graph also runs the [completion translation](../HoiminOracle/HoiminOracle/BudgetCompletionProofs.lean).
With a positive baseline output ID and room for four allocations, the
reset-first handoff establishes the ledger correspondence. Each subsequent
enabled input preserves it and produces the expected completion replies.
The four tracked IDs belong to the report, reset, observation and optional
warning. Terminal analysis and finalization requests use the next free ID.
Rust checks that offset and the number of out-of-order completions, and
retries the completed reset at every accepted prefix.

To regenerate the graph, replace `--check-overlap` with `--output-overlap`.
Run the following from the repository root.

```sh
(cd formal/HoiminOracle && lake exe generate_top_budget_projection -- --check-quint ../quint/traces)
(cd formal/HoiminOracle && lake exe generate_top_budget_projection -- --check-overlap corpus/budget-overlap.jsonl)
cargo test --locked -p hoimin-core --test machine quint_baseline
cargo test --locked -p hoimin-core --test machine quint_verify_budget
```

## Analysis diagnostics

`AnalysisDiagnostics` starts at the last target of an ordinary run. It
covers absent, empty, populated and truncated spools with up to two
warnings. Twelve ITF histories contain 192 transitions, including retries
and idle steps. Lean checks each snapshot and the scripted schedules.
Rust compares warning content, sequence numbers, public requests, phase,
exit status and exact errors. The negative Quint model releases the next
request while the first warning still awaits acknowledgement.

The [Lean model](../HoiminOracle/HoiminOracle/AnalysisDiagnostics.lean)
holds the analysis result until all warnings have been acknowledged.
The [queue proofs](../HoiminOracle/HoiminOracle/AnalysisDiagnosticProofs.lean)
cover arbitrary finite lists, including identical messages. At each
waiting state exactly one warning remains outstanding. A successful
handoff requires all acknowledgements in order. Every valid handoff has
a path if the caller supplies those acknowledgements. There is no
assumption that a caller will eventually respond.

Cancellation and deadlines retire the pending warning. Delivery failure
completes its ID before the machine requests an error diagnostic.
The [completion proofs](../HoiminOracle/HoiminOracle/AnalysisDiagnosticCompletion.lean)
relate these replies to the compact ledger. The proof starts after
consuming the analysis request, assumes room for the warning IDs, and
ends before allocating the successor request. An older output can
complete between warnings without changing the warning IDs. An invalid
spool can still fail validation after the final warning ID passes its
completion check. Rust returns an error without a successor state. Each
rejected edge is tested on a separate copy of the source state.

The [generator](../HoiminOracle/HoiminOracle/Cli/AnalysisDiagnosticsAuditMain.lean) crosses
selection, remaining targets, spool contents, truncation and five warning
lists of length zero to four. Its 180 inputs share 27 distinct graphs
with 5,260 enabled transitions counted across the inputs. For example,
truncation sends an ordinary run to verification, while a selected run
can still read a populated spool. With an empty spool, a nonempty
selection reports a missing candidate.

The [Rust replay](../../crates/hoimin-core/tests/machine/quint_analysis.rs)
uses ordinary, explicit ID, top and sample runs, including empty explicit
and top selections. It inserts the baseline acknowledgement at every
possible position from analysis to the first successor, or leaves it
pending. Across those schedules it checks 43,380 analysis transitions
plus separate baseline callbacks. This is finite evidence for the public
Rust transition function. It covers one worker and stops before completing
the next analysis, candidate read, verification or failure diagnostic.

Run these checks from the repository root. Replace `--check` with
`--output` to regenerate the corpus.

```sh
(cd formal/HoiminOracle && lake exe generate_analysis_diagnostics -- --check-quint ../quint/traces)
(cd formal/HoiminOracle && lake exe generate_analysis_diagnostics -- --check corpus/analysis-diagnostics.jsonl)
(cd formal/HoiminOracle && lake exe generate_analysis_diagnostics -- --sensitivity)
cargo test --locked -p hoimin-core --test machine quint_analysis
```

## Analysis spool handoff

`AnalysisSpool` models two ordered source targets on one worker in a
regular run or a run with one explicitly selected candidate. An untruncated
first reply without a spool advances to the second target. At truncation,
an ordinary run verifies originals, and explicit selection proceeds with
the available populated spool. Both record an incomplete outcome. Explicit
selection rejects a missing final spool or an empty spool with a selected
candidate still missing. The retry schedule samples corrected replies to
the same request following both errors. A deadline between targets retires
the outstanding analysis request. The negative model reads candidates
after truncation in an ordinary run.

The [Lean scan](../HoiminOracle/HoiminOracle/AnalysisScan.lean) works
for any positive number of targets. Its accepted target indices form a
contiguous prefix. Completed targets always reject retries as duplicates.
After a deadline, only the outstanding target returns a late reply.
`report_iff` connects a successful scan step to the warning queue's
release for any finite diagnostic list. The scan cursor omits exit status.
The ITF adapter checks that field separately for the warning-free fixture.

The same `--check-quint` command used for analysis diagnostics checks
ten spool histories with 168 transitions. It requires both rejected
reports before a corrected explicit selection succeeds. Four negative
cases exercise a skipped target, an empty spool classified as absent,
a lost completion and a deadline classified as completion.

Rust replays those histories twice. The second pass adds two identical
warnings to every report. Both acknowledgements must precede spool
validation for a pending target. After a successful report with warnings,
the run stays incomplete. Both passes compare target paths, the
final-target flag, spool token and record count, exit status, and exact
callback errors through the first candidate read or final verification.

```sh
cargo test --locked -p hoimin-core --test machine quint_spool
```

## Explicit candidate streaming

`ExplicitStream` scans up to four records on one worker with two requested
IDs. It applies each selected ID once in discovery order, skipping an
unrequested ID and repeat appearances. End of spool returns the first
unmatched ID until both are discovered. A wrong-worker reply leaves the
read pending. The negative model applies a repeated selected ID again.

Seven ITF histories compare effects, dispatch order, counts, and exact
errors through public transitions. The `Complete` action groups one
successful apply, killed execution, report acknowledgements, and reset.
`partialStep` supplies a corrected reply to the same read after premature
end of spool. See [candidate dispatch proofs and Rust replay](#candidate-dispatch-proofs-and-rust-replay)
for the connection to the ordered model and the generated cases.

## Mutant admission at the run limit

`MutantAdmission` models two workers with a run limit of one and a spool
of one or two candidates. Admission reserves the slot when the first
candidate is handed to apply. A second candidate uses synthetic start and
finish outputs even if the first worker is still applying. The incomplete
status is set when the extra candidate is read, and `NotRun` is counted
when its finish output is acknowledged. A spool with exactly one candidate
can complete successfully. Verification waits for end of spool and both
workers to become idle. The negative model charges the limit when the
mutant process is requested and admits two applies before either starts.

Seven ITF histories compare both workers' pending requests, candidate
identities, apply and process requests, counters, and exit status. The
schedules include a synthetic finish before the admitted worker even
acknowledges apply.

```sh
cargo test --locked -p hoimin-core --test machine quint_explicit
cargo test --locked -p hoimin-core --test machine quint_admission
```

## Active worker failures

`WorkerFailure` starts with one admitted candidate in an ordinary run.
A generic failure at apply, start output, or execution reports the
candidate as `NotRun`. A generic failure at finish output preserves the
classified result and its count. Failure after start acknowledgement
replaces only the finish. The failure diagnostic follows the replacement
output. A report write failure proceeds directly to the diagnostic and
cleanup, then terminates with delivery suppressed. The negative model
replaces a classified result with `NotRun`.

The [Lean trace checker](../HoiminOracle/HoiminOracle/WorkerSettlementFailureITF.lean)
uses the stream model for admission and the same recovery transitions as
the parallel replay below. It checks 168 transitions in ten Quint histories.
Eight altered snapshots test the checker, including an idle step that must
preserve a duplicate verdict. The Rust test checks effects, counts, exit
status and exact errors on the same histories. Normal paths end at the
next read. Failure paths reach termination.

### Parallel failure recovery

The [failure model](../HoiminOracle/HoiminOracle/WorkerSettlementFailure.lean)
starts at any active state of the ordinary candidate stream. The failed
request has completed, so retrying it gives `DuplicateEffect`. All other
requests pending at that instant give `RetiredEffect`. The model assumes
one failure and successful replies to the recovery requests.

* On a generic failure, admission stops immediately. Only loaded candidates
  drain, in spool order. Each receives exactly one count and matching finish.
  A completed execution takes precedence even if its save was pending.
  A previously accepted hit retains its cached status. Other candidates
  receive `NotRun`. After draining, the machine emits one diagnostic, cleans
  up and issues an incomplete report, followed by session close if enabled.
* A report delivery failure leaves all journals unchanged. The only remaining
  requests are the diagnostic and cleanup. This also leaves a sibling's
  pending save uncounted if its count had not yet been committed.

The [recovery proofs](../HoiminOracle/HoiminOracle/WorkerSettlementFailureProofs.lean)
preserve execution, save and reuse records at each delivered position.
The [capacity proof](../HoiminOracle/HoiminOracle/WorkerSettlementCapacity.lean)
equates unfinished journals with occupied worker slots. A sequential read
uses a slot but has no journal yet. Let `k = min(jobs, total)`, with
`total` the number of candidates in the spool. A generic failure takes
at most `2 * k + 3` further replies without a session and `2 * k + 4`
with a session. The [worst-case proof](../HoiminOracle/HoiminOracle/WorkerSettlementPeak.lean)
attains this bound for every plan with positive worker and candidate counts.
Deliver the first `k` candidates, delay all their initial responses and fail
one request. These bounds count replies, with no wall-clock guarantee.

For a resumed first candidate on one worker, the
[correspondence proof](../HoiminOracle/HoiminOracle/WorkerSettlementResumeFailure.lean)
maps both kinds of output failure to this model. It checks the journal and
pending stage after every number of acknowledgements, including attempts
past termination. No unread candidate changes the recovery length.

The [Rust stream test](../../crates/hoimin-core/tests/lean_worker_stream.rs)
injects a generic failure at each of 18,722 pending requests across 7,611
active states. At 5,770 output requests it also injects each of
`ReportIo`, `ReportSerialization` and `ReportState`. Of the 36,032 runs,
34,950 have another request outstanding. The test checks 159,105 recovery
replies and 188,392 late callbacks immediately after failure and after
termination. All 19 nonempty plans attain the predicted worst case.
The [stream graph](#worker-reuse-and-unread-candidates) uses one Rust
history per source state and shares identical recovery sequences. The
replay uses public machine events and omits actual process and storage I/O.

```sh
(cd formal/HoiminOracle && lake exe generate_worker_settlement -- --check-quint ../quint/traces)
(cd formal/HoiminOracle && lake exe generate_worker_settlement -- --check-stream corpus/worker-stream.jsonl)
(cd formal/HoiminOracle && lake exe generate_worker_settlement -- --sensitivity)
cargo test --locked -p hoimin-core --test machine quint_worker_failure
cargo test --locked -p hoimin-core --test lean_worker_stream
```

### Failures during recovery

The [recovery model](../HoiminOracle/HoiminOracle/WorkerSettlementRecovery.lean)
also accepts failures on the recovery requests themselves. A generic
failure on a replacement candidate output reissues that output. The
diagnostic after the drain describes the latest failure. A delivery
failure during the drain discards the outstanding suffix. Once delivery
fails, no new final report or session close can follow.

The [journal proof](../HoiminOracle/HoiminOracle/WorkerSettlementRecoveryJournals.lean)
relates each prefix to the same number of successful candidate replies
in the single-failure model. Retries leave the cursor fixed. Each
original position keeps its execution, save and cache evidence. If all
candidate outputs are acknowledged, every position has one count and
one matching finish, even when cleanup or the report later fails.

Let `r` count generic failures on replacement candidate outputs and
`k = min(jobs, total)`. After the initial generic failure the
[tight bound](../HoiminOracle/HoiminOracle/WorkerSettlementRecoveryLimit.lean)
is `2 * k + 4 + r` replies without a session and `2 * k + 5 + r` with
one. A failed or deferred cleanup adds one diagnostic. Failure of that
diagnostic consumes it. Failure of the final report ends the run
immediately. An initial delivery failure needs at most three replies.
The model assumes fresh effect IDs and available sequence numbers.
Repeated reissues allow arbitrarily long histories, so termination
requires progress on those requests.

[Late stops](../HoiminOracle/HoiminOracle/WorkerSettlementRecoveryStops.lean)
can interleave with replies from cleanup onwards. Erasing these stops
preserves the recovery steps and reply bound. During cleanup the first
confirmed capacity observation wins if no disk stop is already recorded.
The proof projects disk batches to ordered observations. Stops after
cleanup cannot change that choice. The next model covers stops before
cleanup.

The [Rust replay](../../crates/hoimin-core/tests/support/worker_recovery.rs)
expands each control stage and journal position once per distinct recovery
sequence. At a join or retry loop it follows the incoming history to
termination with successful replies. Across 1,462 sequences it visits
41,122 such states and checks 268,328 replies, including 130,152 failures
and 6,786 reissues. It checks each failed ID for a duplicate reply, all
three delivery error types, diagnostic payloads and cleanup details.
The [stop replay](../../crates/hoimin-core/tests/support/worker_recovery_stops.rs)
takes one example of each reachable final stage per plan. It issues
1,827 stops and follows 3,184 further replies. The schedules include
two capacity observations behind a measurement error and a competing
observation in a separate batch. Both replays use the stream commands
above and cover finite histories of the public machine.

### Interruptions before cleanup

The [interrupt model](../HoiminOracle/HoiminOracle/WorkerSettlementRecoveryInterrupt.lean)
starts after a generic or delivery failure in an active stream with a
workspace grant. Its inputs include cancellation, deadline and disk stops
before the cleanup request. It assumes the initial failure did not already
record a disk stop. The late-stop model takes over at cleanup.

* Cancellation or deadline during a replacement output retires its ID
  and issues the same candidate request under a fresh ID. During a failure
  diagnostic these stops switch to original verification. If verification
  fails, another diagnostic follows. Cancellation selects exit code 130.
  Otherwise the infrastructure failure keeps exit code 2.
* The first disk stop issues a diagnostic. Further stops leave that
  diagnostic pending with its original ID and payload. After acknowledgement
  the machine resumes the candidate drain or the finalization path. If
  candidate delivery had failed mid-drain, the previous generic failure
  can still be waiting for its diagnostic. This explains why two histories
  with the same visible delivery error may resume differently.
* A failed disk diagnostic goes directly to cleanup. A generic error on
  that diagnostic can abandon candidate outputs while still allowing
  an incomplete final report. The [journal proof](../HoiminOracle/HoiminOracle/WorkerSettlementRecoveryInterruptJournals.lean)
  accounts separately for acknowledged, abandoned and pending outputs.

Let `B = 2 * min(jobs, total) + (5 if session else 4)`. For an initial
generic failure the [reply bound](../HoiminOracle/HoiminOracle/WorkerSettlementRecoveryInterruptBound.lean)
is `B + r + d + i`. Here `r` counts generic failures on replacement
candidate outputs, `d` counts stops that retire ordinary failure or
verification diagnostics, and `i` is one if a disk stop arrived before
cleanup and zero otherwise. Stop events themselves do not count as
replies. The [construction](../HoiminOracle/HoiminOracle/WorkerSettlementRecoveryInterruptPeak.lean)
attains this bound for every nonempty plan with workers and any values
of these three parameters. The public machine admits arbitrarily many
deadline and verification-failure cycles even after failure of the first
read. This assumes fresh IDs and a caller that keeps sending deadlines.

The [restricted proof](../HoiminOracle/HoiminOracle/WorkerSettlementRecoveryInterruptPolicy.lean)
assumes at most one disk stop, no further cancellation or deadline,
and delivery errors for all failed outputs before cleanup. Under these
assumptions the bound is `B + 2` after a generic failure and five after
an initial delivery failure. Without a disk stop these reduce to `B`
and three. If delivery remains intact through the drain every loaded
candidate has one matching count and finish at cleanup. These hypotheses
reflect the [scheduler's](../../crates/hoimin-cli/src/shell.rs)
`stop_signalled` and `disk_stop_delivered` checks and the
[writer](../../crates/hoimin-cli/src/report/mod.rs) and
[delivery adapter](../../crates/hoimin-cli/src/report/delivery.rs)
error types. The proof is conditional. It does not verify the asynchronous
scheduler or guarantee completion within its shutdown budget.

The [Rust test](../../crates/hoimin-core/tests/support/worker_recovery_interrupt.rs)
replays 1,086,104 transitions across 219,165 combinations of recovery
sequence, control state and journal position. It checks 472,737 retired
IDs, 90,204 retained requests and 13,572 restored diagnostics. One
representative of each of 31,518 cleanup states continues with successful
replies to termination. The same test follows 1,070 complete worst-case
histories from the Lean constructions, including repeated verification
failures and deferred cleanup. Run the stream check and Rust test above
to reproduce the comparison. These CLI tests check the writer and
delivery adapter separately, including failed writes and writer panics.

```sh
cargo test --locked -p hoimin-cli --test report_handler
cargo test --locked -p hoimin-cli --lib report::delivery::tests
```

### Stops queued during serial recovery

A stop can arrive while the [CLI](../../crates/hoimin-cli/src/shell.rs)
waits for a serial session save or candidate write. If the operation
fails within shutdown grace, the CLI submits the failure first. It puts
the stop in `priority_event` for the next iteration. The restricted proof
above assumes an empty queue. A failed save with one finish output left
and a queued deadline already violates that assumption.

The [scheduler model](../HoiminOracle/HoiminOracle/WorkerSettlementRecoveryInterruptScheduler.lean)
consumes one queued stop before polling the disk monitor. Once recovery
starts, `stop_signalled` masks fresh cancellation and deadline requests.
The monitor can still supply one disk stop if none has been delivered.
A queued disk stop consumes that allowance. The remaining events satisfy
the restricted policy.

The [proofs](../HoiminOracle/HoiminOracle/WorkerSettlementRecoveryInterruptSchedulerProofs.lean)
cover finite schedules that reach cleanup. For a generic failure on a
nonempty plan with workers, the reply bound remains `B` plus two if a disk
stop precedes cleanup. An intact drain still counts and finishes each
loaded candidate exactly once. For an initial delivery failure the bound
is three, plus one for a queued cancellation or deadline, plus two for a
disk stop before cleanup. Count replies after the initial failure and
exclude stop events. The following sequence attains six.

1. A queued cancellation starts verification. Verification fails.
2. A disk stop retires the pending diagnostic. Its own diagnostic succeeds.
3. Verification fails again and its diagnostic succeeds.
4. Cleanup is deferred and the cleanup diagnostic succeeds.

The [grace model](../HoiminOracle/HoiminOracle/WorkerSettlementRecoveryInterruptSchedulerGrace.lean)
requires a completion strictly before the cutoff. For cancellation this
cutoff is the earlier of the first request time and the run deadline,
plus grace. When cancellation and the deadline are both ready, cancellation
wins selection. A cancellation requested at or after the deadline keeps
the total timeout budget. A disk stop starts its grace at observation.
If the wait expires, the scheduler submits neither the failed completion
nor the queued stop to the machine.

The [CLI test](../../crates/hoimin-cli/src/shell/tests/recovery_scheduler.rs)
compares 43 serial [Lean histories](../HoiminOracle/corpus/worker-scheduler.jsonl)
and 183 transitions with the dispatch loop. It pauses a SQLite commit
or a candidate start or finish write, then controls cancellation, the
clock and disk measurements. It compares accepted events, subsequent
requests, ID retirement, machine exit codes and disk stop presence.
The longest cases edit a temporary input file to make both verifications
fail. The machine retains code 130 for cancellation or 2 for deadline,
and the outer CLI returns a deferred cleanup error. Twelve waits expire
with no recovery transitions. The test checks the reason returned while
the operation was still blocked. Five altered scheduler decisions test
whether the generated histories distinguish changes in behavior.

These examples use one worker, a fresh session and no disk stop recorded
by the initial failure. The proofs assume representable clock arithmetic.
The exact cutoff equality is checked in Lean. The CLI runs exercise both
sides of the cutoff. They do not exhaust asynchronous interleavings or
prove that shutdown finishes on time.

```sh
(cd formal/HoiminOracle && lake exe generate_worker_settlement -- --check-scheduler corpus/worker-scheduler.jsonl)
(cd formal/HoiminOracle && lake exe generate_worker_settlement -- --sensitivity)
cargo test --locked -p hoimin-cli --lib shell::tests::recovery_scheduler::
```

### Cancellation requests and process admission

[`RunControl::cancel`](../../crates/hoimin-cli/src/shell.rs) records the
first cancellation time before it acquires the shared
[spawn lock](../../crates/hoimin-cli/src/process/mod.rs). The request
becomes visible to dispatch when a caller sets the cancellation flag
under that lock. Another caller can publish first. A timestamp alone
does not close the gate.

[CancellationGate](../HoiminOracle/HoiminOracle/CancellationGate.lean)
tracks pending callers, dispatch, task insertion and the second check
before spawning. The [proofs](../HoiminOracle/HoiminOracle/CancellationGateProofs.lean)
cover arbitrary finite histories in this model. Dispatch holds the
lock through task insertion. Once cancellation is published, neither
the insertion count nor the spawn attempt count can increase. An
already queued task can still return a cancellation. At most one
insertion is unmatched because this model tracks one task at a time.
The shutdown budget uses the first recorded time in the history,
regardless of the order in which the callers publish.

The [generator](../HoiminOracle/HoiminOracle/CancellationGateCases.lean)
names two callers by recording order. It interleaves their record and
publish operations with a single dispatch, insertion and spawn check.
The [64 histories](../HoiminOracle/corpus/cancellation-gate.jsonl)
contain seven dispatch refusals, 33 cancellations between insertion
and spawn, and 24 spawn attempts. In 24 histories the second caller
publishes first. The [Rust replay](../../crates/hoimin-cli/src/shell/tests/cancellation_gate.rs)
checks 434 transitions for a baseline and repeats them for a mutant.
It pauses real cancellation calls after recording. A paused Tokio
clock supplies the timestamps while a separate runtime controls the
first poll of the process task.
The test checks the shared lock and flag, the timestamp at wakeup,
waiters registered after each step, the task count, the process
completion and the resulting shutdown budget.

These internal fixtures exercise the dispatch and insertion boundary
identified in [SHUT-03](../../docs/development/work/reports/2026-08-09-shutdown-orchestration-coverage-worksheet.md).
They require private controls unavailable through the public CLI.
The run deadline stays open during the spawn check and the independent
process token is live. The model serializes lock acquisition and publication.
It does not prove fairness, model the internals of Tokio notification,
or cover arbitrary simultaneous process tasks. The
[baseline shell runs](#baseline-warnings-and-shell-shutdown) also test
two callers across a real run's deadline using a controlled clock.

```sh
(cd formal/HoiminOracle && lake exe generate_process_output -- --check-cancellation-gate corpus/cancellation-gate.jsonl)
cargo test --locked -p hoimin-cli --lib shell::tests::cancellation_gate
```

### Cancellation with multiple queued tasks

[CancellationPool](../HoiminOracle/HoiminOracle/CancellationPool.lean)
tracks distinct process effect IDs under one spawn lock. Each ID has
one dispatch opportunity. Worker slots can be reused across effects
outside the model. There is no fixed bound on queued tasks in the
proofs. The [projection](../HoiminOracle/HoiminOracle/CancellationPoolProjection.lean)
keeps all cancellation records and publications and drops actions on
other IDs. Every projected run obeys the single-task rules above.
Publication freezes each ID's insertion and spawn attempt counts.

With the lock free, a [batch of spawn checks](../HoiminOracle/HoiminOracle/CancellationPoolDrain.lean)
succeeds exactly when the IDs are distinct and queued. Permuting them
preserves the result. Splitting a batch at the first publication gives
attempts before publication and cancellations after it. Other tasks
keep their states. These are finite history results. The proofs make
no claim about when a waiting task will be scheduled.

The [generator](../HoiminOracle/HoiminOracle/CancellationPoolCases.lean)
emits [918 histories](../HoiminOracle/corpus/cancellation-pool.jsonl).
For two tasks it names two callers by recording order and the tasks
by dispatch order. A refused dispatch ends further dispatch. Across
902 histories, 736 tasks attempt a spawn, 894 return a cancellation,
167 are refused and seven stay idle. The other 16 histories queue
four tasks, then place each possible subset before one caller's
publication and the rest after it.

The [Rust test](../../crates/hoimin-cli/src/shell/tests/cancellation_gate/pool.rs)
pauses real mutant requests in setup. It releases each four-task
subset together and matches completions by worker and effect ID in
any order. It replays each split twice. The second replay holds the
earlier tasks after child reap and before joining output. Later
cancellations must arrive while those joins are still pending.
The test uses a successful command, a live process token and an open
run deadline at spawn. The test controls are internal to the CLI.

[Outstanding ID proofs](../HoiminOracle/HoiminOracle/CancellationPoolOutstanding.lean)
relate every generated checkpoint to an independent count of insertions
and returns under the two completion schedules. After publication the
set can only shrink. Rust checks the final row of each concurrent group
and every individual step outside groups. Across 934 replays it compares
9,045 sets of IDs and task counts. At the 5,075 checkpoints with pending
work, a zero-budget drain must report both reap and output evidence
incomplete. After all joins the test requires both flags and no errors.
The proofs concern the gate and these observation schedules. They do
not establish correctness of arbitrary child lifecycles or Tokio itself.

```sh
(cd formal/HoiminOracle && lake exe generate_process_output -- --check-cancellation-pool corpus/cancellation-pool.jsonl)
cargo test --locked -p hoimin-cli --lib shell::tests::cancellation_gate::pool
```

### Two workers sharing a deadline and cancellation signals

[TimedAdmission](../HoiminOracle/HoiminOracle/TimedAdmission.lean)
starts after dispatch and insertion. The [process handler](../../crates/hoimin-cli/src/process/mod.rs)
checks the shared process token and the run deadline at entry. It
checks the external cancellation flag, the token and the deadline
under the spawn gates after setup. Equality with the deadline counts
as expiry. If cancellation and expiry coincide, the result depends
on which signal the handler reads at that point. This table assumes
that the signals remain stable throughout each check. The [individual
reads](#inside-process-admission-checks) can also straddle a cancellation.

| Signals at the cutoff | Entry | After successful setup |
| --- | --- | --- |
| Neither | Expired | Expired |
| External flag only | Expired | Cancelled |
| Process token, with or without the external flag | Cancelled | Cancelled |

For any finite run in this model, publication, a token stop or expiry
prevents further attempts. While the token stays live and time remains,
[projection](../HoiminOracle/HoiminOracle/TimedAdmissionProjection.lean)
erases setup and clock steps and recovers a valid shared pool run.
An external cancellation records and publishes in one operation here.
The [pool replay](#cancellation-with-multiple-queued-tasks) separately
interleaves records and publications by different callers.

The [enumeration proof](../HoiminOracle/HoiminOracle/TimedAdmissionCases.lean)
covers two queued tasks, one optional publication and one optional token
stop. Each task can enter once and reach the second check at most once.
Enumeration stops when both outcomes are final. The search depth of six
follows from the number of operations still available. Ticking once per
operation with deadlines zero through seven yields
[704 schedules](../HoiminOracle/corpus/timed-admission.jsonl).

The [clock proof](../HoiminOracle/HoiminOracle/TimedAdmissionClock.lean)
shows why these schedules also represent arbitrary nonnegative gaps
between operations. For a fixed order, counting the observations
strictly before the cutoff suffices to reproduce both tasks' phases at
every step. Equal timestamps retain the listed order. The proof preserves
admission decisions. Publication times and shutdown budgets can differ.

The [Rust replay](../../crates/hoimin-cli/src/shell/tests/cancellation_gate/timed.rs)
uses two worker workspaces and the shell's `worker_process_request` and
`spawn_process`. Each schedule runs first at one nanosecond per step,
then with every early operation at the origin and every other operation
exactly at a one-second cutoff. Lean also proves this second timing
preserves the emitted phases. Rust compares 7,004 observations across
1,408 runs. A missing executable makes a spawn attempt observable as
`process.spawn`. The test also checks effect and worker IDs, spool
directory creation, task counts and final drain evidence.

The tests pause each task before its entry checks and again if it
reaches setup. The model treats each check as atomic. It omits setup failures,
signals arriving between individual reads within a check, successful
child execution and the rest of the shell event loop.

```sh
(cd formal/HoiminOracle && lake exe generate_process_output -- --check-timed-admission corpus/timed-admission.jsonl)
cargo test --locked -p hoimin-cli --lib shell::tests::cancellation_gate::timed
```

### Inside process admission checks

[AdmissionReads](../HoiminOracle/HoiminOracle/AdmissionReads.lean)
follows one [owned process request](../../crates/hoimin-cli/src/process/mod.rs).
Each row describes the state immediately before an operation. A refusal
ends the trace at that operation.

| Operation | Spawn locks already held | Reason to stop |
| --- | --- | --- |
| Read the process token on entry | Neither | Token set |
| Read the entry clock | Neither | Deadline reached |
| Acquire the external lock and read its flag | Neither | External flag set |
| Acquire the token lock and read its flag | External | Token set |
| Read the final clock | Both | Deadline reached |
| Call `OwnedRoot::spawn` | Both | Attempt observed |

**Entry can require two observations.** In one replay the token is live
at 2 ns, cancellation takes effect at 3 ns and the entry clock reads the
4 ns deadline. The handler returns `process.deadline.before_spawn`.
Before 3 ns an atomic check would have allowed setup. From 3 ns onward
it would have returned cancellation. Lean proves that no instantaneous
entry check with token precedence can explain this sequence.

More generally, let `first` be the token read, `signal` the time when
the token becomes set and `second` the clock read. Assume that a read
at `signal` sees the new value. The theorem `entry_linearizable` proves
that a single observation between the two reads can explain the result
exactly when the following ordering **does not** hold.

```text
first < signal <= deadline <= second
```

**The last clock sample determines admission.** Both locks prevent
publication between each flag read and the spawn call. The decision
agrees with the atomic spawn check in the [two-worker model](#two-workers-sharing-a-deadline-and-cancellation-signals).
Time can still advance between the final sample and the call. In 12
replays the final sample is early and the call reaches the cutoff.
These are attempts to run a missing executable. They give no evidence
of when a successful child would start.

The [generator](../HoiminOracle/HoiminOracle/AdmissionReadsCases.lean)
pairs seven choices for each signal (absent or one of six checkpoints)
with eight deadline positions. A signal at a checkpoint runs before
that operation if its lock is available. Signals scheduled beyond an
early return are skipped. The [392 inputs](../HoiminOracle/corpus/admission-reads.jsonl)
include repeated prefixes. For any nondecreasing clock, choosing the
first checkpoint at or beyond the cutoff preserves the visited rows
and the outcome. The [lock proof](../HoiminOracle/HoiminOracle/AdmissionReadLocks.lean)
connects those rows to acquisition, waiting callers and the flags after
the callers return.

The [Rust replay](../../crates/hoimin-cli/src/process/admission_reads.rs)
checks 1,142 observations with a paused Tokio clock. It advances two
nanoseconds per operation, injecting requests halfway between samples.
In 61 inputs a competing thread confirms that its lock is already
held before it signals the driver to proceed. The test observes locks
and flags while the worker is paused and checks the flags again after
joining the callers. It also checks the error code and spool directory.
The test controls the acquisition order. It does not measure scheduler
fairness or time spent inside the operating system.

```sh
(cd formal/HoiminOracle && lake exe generate_process_output -- --check-admission-reads corpus/admission-reads.jsonl)
cargo test --locked -p hoimin-cli --lib process::admission_reads
```

### Process admission reads across workers

[SharedAdmission](../HoiminOracle/HoiminOracle/SharedAdmission.lean)
starts with distinct queued effects that share the external gate, process
token and run deadline. Each worker advances through the six
[admission checkpoints](#inside-process-admission-checks). An explicit
owner holds the external mutex alone or both mutexes. A request can
remain pending until its caller publishes the flag. Another worker may
acquire the lock first.

The [ownership and cutoff proofs](../HoiminOracle/HoiminOracle/SharedAdmissionProofs.lean)
apply to finite histories with no fixed worker bound. Once either flag
is published, no further spawn call is possible. Expiry alone permits
at most one later call. Only the worker that already passed its final
clock check and still holds both locks can make that call, and it can do
so at most once. The [per-worker projection](../HoiminOracle/HoiminOracle/SharedAdmissionProjection.lean)
reconstructs the same terminal checkpoint from the flag and clock
samples that worker observed.

For example, worker 0 can pass its final clock check and pause before
calling spawn. The external caller requests cancellation and the deadline
expires. Worker 0 can still attempt spawn. When it releases the locks,
the next acquisition determines the outcome for a prepared worker 1.

| Next to obtain the external mutex | Outcome for worker 1 |
| --- | --- |
| The cancellation caller | Worker 1 observes the external flag and returns cancellation. |
| Worker 1 | With a live token, worker 1 reaches its clock check and returns expiry. |

The [two-worker graph](../HoiminOracle/HoiminOracle/SharedAdmissionGraph.lean)
keeps only whether the deadline has been reached. The
[trace proofs](../HoiminOracle/HoiminOracle/SharedAdmissionTrace.lean)
establish both directions of this reduction. An arbitrary clock advance
leaves the frame unchanged or crosses the deadline. Conversely, every
graph path has a witness with a unit deadline. The graph allows one
request per channel. Once both workers finish, only pending publications
remain in scope.

The [enumerator](../HoiminOracle/HoiminOracle/SharedAdmissionCases.lean)
visits 974 states, including 116 terminal states, and records 2,327
edges in the [numbered table](../HoiminOracle/corpus/shared-admission.jsonl).
The [table proof](../HoiminOracle/HoiminOracle/SharedAdmissionTable.lean)
shows that, if the executable certificate passes, following indices from
row zero agrees with model execution for any sequence of operations.
The generator checks the table, then verifies rejection of a missing edge
and an edge redirected to a different valid row.

The [Rust replay](../../crates/hoimin-cli/src/process/admission_reads/shared.rs)
uses two paused runtimes synchronized to the same deadline. Each real
process handler can pause while the other advances. At the external
lock checkpoint the worker also tries the mutex without blocking. The
driver checks progress, lock ownership, clock class, pending callers,
flags, effect IDs, error codes and spool creation. It selects 564 paths
to visit every state and edge in 6,308 steps. This covers individual
transitions across selected histories. It does not replay every path
or prove that the runtime schedules every waiting caller. The commands
use missing executables, so the model ends at the attempt or refusal.

```sh
(cd formal/HoiminOracle && lake exe generate_process_output -- --check-shared-admission corpus/shared-admission.jsonl)
cargo test --locked -p hoimin-cli --lib process::admission_reads::shared
```

### From admission to child cleanup

[ChildLifecycle](../HoiminOracle/HoiminOracle/ChildLifecycle.lean)
follows one child through a successful spawn and supervisor attachment.
Other workers can still take steps in the
[shared admission model](#process-admission-reads-across-workers).
The spawn call consumes its permission immediately. Both mutexes remain
held through attachment. Between the two unlocks, a waiting token caller
can publish while an external caller and competing spawns remain blocked.

The [refinement proofs](../HoiminOracle/HoiminOracle/ChildLifecycleProofs.lean)
project each valid finite history back to shared admission. They also show
that dropping the waiter at any point preserves the rest of the execution
except for the waiter flag. At a poll, the first ready branch wins.

| Condition in priority order | Selection |
| --- | --- |
| Process token or output cancellation ready | Cancel |
| Timer for the earlier local or run deadline ready | Time out |
| Child wait ready | Take the wait result |
| Nothing ready | Keep watching |

The external start gate alone cannot cancel an attached child. A later
token publication cannot revise a selection. The
[history proof](../HoiminOracle/HoiminOracle/ChildLifecycleTrace.lean)
reconstructs the admission samples and reads milestones from the event
stream. Every settled trace releases the token lock and the external
lock, starts watching, makes one selection, records process and output
evidence in order and finishes the task. Until then, this request blocks
a successful drain even after both completion guards have dropped.
The two evidence bits remain independent at settlement.

The [case generator](../HoiminOracle/HoiminOracle/ChildLifecycleCases.lean)
covers all 16 poll inputs and 80 schedules. Each schedule combines an
external request or none, five cancellation patterns, four clock patterns
and two waiter lifetimes. The run deadline is four seconds from the
origin. In one pattern the final admission read passes at zero and the
clock advances to five seconds before the call. The child still starts.
With no cancellation ready it times out on the first ready timer poll.

The [Rust replay](../../crates/hoimin-cli/src/process/admission_reads/lifecycle.rs)
reads the [generated cases](../HoiminOracle/corpus/child-lifecycle.jsonl).
It tests the selector with controlled futures, then runs real subprocesses
on the portable backend. It checks mutexes before and after attachment,
publication flags, all three activity counters, the selected branch and
shutdown reports. In 40 schedules the caller drops its future immediately
after the first poll. The clock resumes after selection so cleanup retries
can run. The replay observes 48 cancellations, 24 timeouts and 8 exits.

The model takes timer and wait readiness as inputs. It makes no progress
guarantee about the OS or Tokio. Process and output evidence are inputs
from cleanup, and the real-child cases expect both to succeed. The model
reports one request's contribution at a paused checkpoint. Concurrent
drain snapshots, prior failures on a reused handler and backend close
errors are outside this check.

```sh
(cd formal/HoiminOracle && lake exe generate_process_output -- --check-child-lifecycle corpus/child-lifecycle.jsonl)
cargo test --locked -p hoimin-cli --lib process::admission_reads::lifecycle
```

### Shared drain counters and shutdown observations

[DrainAccounting](../HoiminOracle/HoiminOracle/DrainAccounting.lean)
tracks a slot for each request using one process handler or its clones.
Direct calls to `run` register on first poll. Shell workers register
[at dispatch](#shell-dispatch-and-registration). The supervisor adds
a second registration through resource destruction. The process and
output guards use separate counters. Dropping either guard without
completion sets its failure flag permanently for this handler.

The [accounting proofs](../HoiminOracle/HoiminOracle/DrainAccountingProofs.lean)
relate updates on three counters and two flags to the sum of the slots
for any finite interleaving. A decrement always has a live registration.
The aggregate report is the componentwise conjunction of the slot
reports. Each [child history](#from-admission-to-child-cleanup) embeds
in a slot with arbitrary other requests present. The model also covers
early returns and a supervisor that outlives its task.

| Observed state | Reap evidence | Output evidence | Backend close |
| --- | --- | --- | --- |
| Active work at an expired poll | No | No | Skipped |
| Idle after a lost reap only | No | Yes | Subject to deadline |
| Idle after a lost output join only | Yes | No | Subject to deadline |
| Idle after both losses | No | No | Subject to deadline |
| Idle without loss | Yes | Yes | Subject to deadline |

The last four rows retain their evidence even when close times out.
In the [reduce cleanup model](../HoiminOracle/HoiminOracle/ReduceShutdownCleanupModel.lean),
authorization additionally requires successful backend close and a
joined monitor. A later successful child cannot repair earlier loss.

The [snapshot proof](../HoiminOracle/HoiminOracle/DrainSnapshot.lean)
uses the order of the three counter loads and the two failure loads.
After dispatch stops, a zero lifecycle count leaves no enabled move.
A positive first count prevents success on that iteration even if
every task finishes before the next load. With time remaining, the
caller can retry. The proof assumes ordered observations of registered
work and no counter overflow. It does not verify the compiler
or Rust memory model.

Dispatch must stop before draining. If a request registers just after
a zero first load, a poll can still return both positive flags while
the new request is queued. The Rust test pauses the actual drain
between loads and checks this counterexample and the reverse order.
It uses a zero budget to prevent backend close.

The [case generator](../HoiminOracle/HoiminOracle/DrainAccountingCases.lean)
encodes 26 local states and 39 transitions in the
[table](../HoiminOracle/corpus/drain-accounting.jsonl). Each row gives
the counters, failure flags and report alongside every second state.
The [Rust replay](../../crates/hoimin-cli/src/process/drain_accounting.rs)
uses real guards, blocking owners and the public drain across handler
clones. It visits 676 ordered pairs and 2,028 edges. It exercises each
edge from a constructed history, so this finite replay does not cover
every schedule. A separate test seeds four combinations of completion
evidence using guards, then holds two real requests at the output join
and checks the evidence after they finish and across repeated drains.

```sh
(cd formal/HoiminOracle && lake exe generate_process_output -- --check-drain-accounting corpus/drain-accounting.jsonl)
cargo test --locked -p hoimin-cli --lib process::drain_accounting
```

### Shell dispatch and registration

The [shell](../../crates/hoimin-cli/src/shell.rs) used to enqueue a
wrapper before the first poll of `ProcessHandler::run` registered work.
A drain between those events could see zero tasks. Requesting abort on
the wrapper also leaves a window before the executor actually drops it.

Both baseline and mutant submissions now call
[`register_run`](../../crates/hoimin-cli/src/process/mod.rs) under
the dispatch lock before insertion. The registration moves into the
owned task on the first poll. Dropping an unpolled wrapper releases
the registration. Once ownership transfers, dropping the waiter leaves
the registration active until the owned task finishes. Direct public
calls to `run` still register on their first poll.

[DispatchRegistration](../HoiminOracle/HoiminOracle/DispatchRegistration.lean)
projects a history of wrappers onto the
[gate](#cancellation-requests-and-process-admission) and
[drain counters](#shared-drain-counters-and-shutdown-observations).
The number of lifecycle registrations equals the number of insertions.
The model groups registration and insertion into one operation under
the lock. Aborting, polling and completing previously inserted work
cannot create another registration.

The [shutdown proof](../HoiminOracle/HoiminOracle/DispatchRegistrationProofs.lean)
covers two ways to stop dispatch. External cancellation publication
excludes a held grant and prevents new grants. The scheduler can also
stop offering work once there is no outstanding grant. Recording a
cancellation timestamp alone is insufficient. In either case the
ordered drain observation agrees with the first load under the same
assumptions as the snapshot proof. The [scheduler proof](#shell-dispatch-during-drain)
derives the stop condition for inner and outer drain entry.

The [enumerator](../HoiminOracle/HoiminOracle/DispatchRegistrationCases.lean)
covers every interleaving of three scripts per worker after a baseline
and a mutant have been submitted. A wrapper can be dropped before its
first poll, dropped after the handoff, or retained to receive a result.
The [Rust replay](../../crates/hoimin-cli/src/shell/tests/dispatch_registration.rs)
runs all [154 schedules](../HoiminOracle/corpus/dispatch-registration.jsonl)
both with and without external publication. A shared process token
cancels the requests before OS spawn. Two single-threaded runtimes
control task progress independently. A third observes the exact
lifecycle count and zero-budget drain report at 2,648 checkpoints.
The replay covers wrapper ownership. Actual child processes are
covered by the [child lifecycle replay](#from-admission-to-child-cleanup).

```sh
(cd formal/HoiminOracle && lake exe generate_process_output -- --check-dispatch-registration corpus/dispatch-registration.jsonl)
cargo test --locked -p hoimin-cli --lib dispatch_registration
```

### Shell dispatch during drain

The [scheduler](../../crates/hoimin-cli/src/shell.rs) can return to the
effect queue after an inner drain, for example to handle a late disk
stop. [ShellDrain](../HoiminOracle/HoiminOracle/ShellDrain.lean) tracks
who can dispatch during that interval. The scheduler cannot enter the
drain with an outstanding grant. While it awaits cleanup, workers can
still make spawn decisions for requests already registered. The outer
finalizer has no dispatch loop.

The [proof](../HoiminOracle/HoiminOracle/ShellDrainProofs.lean) uses
the raw disk transition before its invariant check. Recording either
process result rules out every later guarded dispatch, even after the
scheduler resumes. No accepted disk event can reset the result to
pending. For any finite continuation from drain entry, the projected
wrapper history contains no new registration. This supplies the stop
condition for the [ordered poll](#shared-drain-counters-and-shutdown-observations)
without requiring external cancellation.

The [case generator](../HoiminOracle/HoiminOracle/ShellDrainCases.lean)
pairs 15 prefixes of process, output and monitor results with eight
fresh observations. The [Rust replay](../../crates/hoimin-cli/src/shell/tests/shell_drain.rs)
checks the guard classification of analysis, baseline and mutant work
and calls [execution finalization](../../crates/hoimin-cli/src/shell/finalization.rs)
directly. Across [120 cases](../HoiminOracle/corpus/shell-drain.jsonl)
it checks admission, counters, retained results and quiescence. Partial
prefixes exercise recovery by seeding individual components. Some input
pairs cannot arise in a normal run because the shell can reuse a
successful drain. The measurement is quiescent throughout this replay.

Separate [shell tests](../../crates/hoimin-cli/src/shell.rs) pause the
final measurement after the inner process wait. They compare the
guarded dispatch count at that point and at loop exit for a healthy
sample, a late reserve breach and a measurement timeout. The proof
assumes one scheduler, the modeled ordering of admission and grant,
and no independent caller submitting through the same handler. The
tests sample the asynchronous loop. They do not prove its call order
or eventual worker completion.

```sh
(cd formal/HoiminOracle && lake exe generate_process_output -- --check-shell-drain corpus/shell-drain.jsonl)
cargo test --locked -p hoimin-cli --lib -- shell_drain final_disk_sample_observes_capacity expired_final_measurement_defers_cleanup
```

### Effect routing and registration order

A configured run and a verified plan each move a fresh shell context
into the [scheduler](../../crates/hoimin-cli/src/shell.rs). The public
`execute_effect` adapter can run a worker directly with a mutable
context. The scheduler uses a narrower `SerialEffect` type for futures
it may interrupt. That type has no baseline or mutant variant. Worker
submission instead passes through disk admission, environment
preparation and the [dispatch lock](#shell-dispatch-and-registration).

[EffectRouting](../HoiminOracle/HoiminOracle/EffectRouting.lean) covers
all 18 `RunEffect` variants. The [renderer](../HoiminOracle/HoiminOracle/EffectRoutingRust.lean)
produces the guard predicate and match arms from the same Lean functions
used in the proofs. CI compares the resulting text byte for byte with the
[Rust module](../../crates/hoimin-cli/src/shell/routing.rs).
The match has no wildcard, so adding a core variant also requires a
routing decision. To update the table, change the model, generate to a
temporary path with `--output-effect-routing` and review the diff.

The [proofs](../HoiminOracle/HoiminOracle/EffectRoutingProofs.lean) project
each finite history onto the [drain model](#shell-dispatch-during-drain).
Inserted IDs followed by any outstanding grant form a subsequence of
the pending, prepared worker IDs. The number of registrations plus the
outstanding grant is at most the disk dispatch count. A stale request,
a preparation failure, a submitted baseline and a cancelled mutant give
a concrete example with three disk admissions and one registration.

During unit tests, [the handler](../../crates/hoimin-cli/src/process/mod.rs)
records registration IDs across its clones. The [scheduler audit](../../crates/hoimin-cli/src/shell/tests/shell_drain.rs)
compares them in order with actual submissions at inner drain entry,
on entry to outer finalization and on its normal return. A negative
test registers work through another clone and drops it without polling.
The active count returns to zero, but the extra ID remains detectable.

The model takes pending status and preparation outcomes as inputs.
It treats gate operations during preparation as occurring before the
offer. A disk check that interrupts the scheduler before admission
can leave a requeued effect for a later offer. The source comparison covers classification. The renderer,
the surrounding Rust control flow and the absence of other submission
sources still require review and runtime checks.

```sh
(cd formal/HoiminOracle && lake exe generate_process_output -- --check-effect-routing ../../crates/hoimin-cli/src/shell/routing.rs)
cargo test --locked -p hoimin-cli --lib -- shell_drain direct_baseline_effect direct_mutant_effect cancellation_under_the
```

### Pending effects and retries

[EffectQueue](../HoiminOracle/HoiminOracle/EffectQueue.lean) derives the
pending bit from the completion ledger at dequeue. A pop followed by
a retry restores the same head before the next machine transition.
A sweep removes stale entries without reordering the survivors.
The [proofs](../HoiminOracle/HoiminOracle/EffectQueueProofs.lean)
show that submissions, any held grant and the remaining queue have
strictly increasing IDs. After retirement with no outstanding grant,
no old ID can reach the dispatch lock or be inserted. This assumes
that the machine returns each batch in fresh allocation order.

The [replay](../HoiminOracle/HoiminOracle/EffectQueueReplay.lean)
produces traces of that model. The [cases](../HoiminOracle/HoiminOracle/EffectQueueCases.lean)
combine three early stops, one repeated late stop kind and two cleanup
outcomes. A disk stop can protect an existing run_started request.
Deferred cleanup puts the request back before reporting its failure.
The [Rust driver](../../crates/hoimin-cli/src/shell/tests/effect_queue.rs)
compares queue snapshots and retired IDs for [162 histories](../HoiminOracle/corpus/effect-queue.jsonl).
The initial target request uses a placeholder ledger kind because it
is always retired before any reply. Scheduler unit tests also reconstruct
the queue from actual transition outputs, accepted completions and stop
outcomes. These tests do not prove all asynchronous schedules.

```sh
(cd formal/HoiminOracle && lake exe generate_process_output -- --check-effect-queue corpus/effect-queue.jsonl)
cargo test --locked -p hoimin-cli --lib effect_queue
```

### Shutdown budgets near the clock limit

[ShutdownWindow](../HoiminOracle/HoiminOracle/ShutdownWindow.lean)
models checked addition in whole ticks. When the sum fits, the cutoff
agrees with the scheduler's grace model. If adding grace to the selected
start time fails, the cutoff equals that start time. No completion
sampled at or after it passes the strict check. The first established
budget retains its deadline and cause throughout a finite event sequence.
An unrelated event returns no budget and leaves the active one intact.

The order of operations matters. Suppose the last tick is 10 and grace
is 4. A run deadline of 6 gives cleanup a cutoff of 10. A measurement
failure at 8 cannot add grace and has a cutoff of 8. The earlier cutoff
wins, so the cause is failure. With a clock that can reach 12, cleanup
wins at 10 and the cause is total timeout. Cleanup also wins ties.

The [Rust test](../../crates/hoimin-cli/src/shell/tests/shutdown_window.rs)
replays [186 inputs](../HoiminOracle/corpus/shutdown-window.jsonl)
using one-second ticks. It runs each at an ordinary origin and ten
seconds before the last representable whole-second tick relative to
the current instant. Each run starts with either an empty budget or
one of three existing budgets. The 1,488 comparisons check the
returned budget and the retained state. They include delayed cancellation,
measurement failure during cleanup and outer finalization. The test
supplies the first cancellation time directly and calls the budget
helpers. It does not advance the system clock or run a process near
the platform limit.

```sh
(cd formal/HoiminOracle && lake exe generate_process_output -- --check-shutdown-window corpus/shutdown-window.jsonl)
cargo test --locked -p hoimin-cli --lib shell::tests::shutdown_window
```

### Recovery after disk admission refusal

A write can fail because its projected size reaches the workspace limit
or would leave too little free space. The machine records the refusal
with a code and message. There is no measured byte count. The monitor
may still publish an observation. Treating the presence of a primary
error as proof of monitor delivery misses this transition.

The [admission proof](../HoiminOracle/HoiminOracle/WorkerSettlementRecoveryInterruptAdmission.lean)
shows that a subsequent disk stop has the same effect on recovery as a
deadline. It retires the current ID, reissues a pending candidate output
or switches a pending notice to verification. It cannot add a separate
disk diagnostic. Even with arbitrary stops and generic output retries,
every loaded candidate has exactly one count and matching finish at
cleanup if delivery remains intact.

The [scheduler proof](../HoiminOracle/HoiminOracle/WorkerSettlementRecoveryInterruptAdmissionBound.lean)
tracks monitor delivery separately. Under the same restrictions on
replies and queued stops as above, recovery takes at most `B + 1`
replies on a nonempty plan with workers. In a history attaining this
bound, the monitor interrupts the last diagnostic after all candidate
outputs succeed. Verification fails, its diagnostic succeeds and cleanup
reports a problem. The construction assumes the initial active request
can return an admission failure. It does not establish that every CLI
handler can return this error.

The [evidence proof](../HoiminOracle/HoiminOracle/WorkerSettlementRecoveryInterruptAdmissionEvidence.lean)
uses the existing projected stop and cleanup models. A later sample leaves
the primary unchanged. Subsequent accepted errors extend the secondary
list in order, omitting the primary and duplicates. The fixtures compare
both code and message and use one code for ordinary failures.

The [public machine replay](../../crates/hoimin-core/tests/support/worker_recovery_admission.rs)
injects both refusal codes into 1,328 distinct ordinary recovery paths.
It compares 355,486 replies and 387,942 stops across 153,510 states,
checks 208 worst-case histories and follows 24,196 cleanup states to
termination. For each refusal it also interrupts seven diagnostics with
disk stops and fails each verification. It checks 18,592 secondary lists
and the final report. These repeated stops exercise the public machine.
The CLI monitor supplies at most one stop in this phase.

### Report acknowledgement after cleanup

The [CLI comparison](../../crates/hoimin-cli/src/shell/tests/recovery_scheduler.rs)
adds four histories to the 43 serial histories above. They use a real
child process that writes up to 512 KiB only during mutant execution.
A 128 KiB workspace limit causes the output spool to refuse a write.
A test meter controls when the monitor reports a separate reserve breach.
The report keeps the original refusal with no measured byte counts.

The first comparison predicted that acknowledging the cleanup diagnostic
would lead to two more replies after a deferred cleanup. The CLI wrote
the report and returned an error before either reply. The
[finalization proof](../HoiminOracle/HoiminOracle/WorkerSettlementRecoveryInterruptSchedulerFinalization.lean)
now relates the submitted replies to the full machine history. It assumes
successful diagnostic output, no unrelated finalization errors and a
successful session commit when requested.

| Execution cleanup | Report written | Output acknowledged | SQLite run |
| --- | --- | --- | --- |
| Clean | Yes | Yes | Finished, incomplete |
| Failed with a known remaining root | Yes | Yes | Finished, incomplete |
| Deferred | Yes | No | Unfinished, incomplete |

The table assumes successful final capacity, write, flush and delivery
cleanup checks. The execution root and delivery root have separate
cleanup results. The two cases with a cleanup problem also change the
original file before verification. A confirmed cleanup failure reaches
the seven-reply bound for one pending finish with a session. A deferral
ends after five replies. The CLI comparison checks all 212 submitted
transitions in the 47 histories, including SQLite readback in the four
spool cases. It supplies the two withheld replies only to a copy of the
public machine. The sensitivity check covers seven changes, including
masking the monitor and acknowledging a report after deferral.

Run the scheduler commands above and the
[parallel failure recovery commands](#parallel-failure-recovery) to
repeat both comparisons.

### Final JSONL write after a rejected save

A single worker executes a candidate in a fresh session. SQLite rejects
the candidate transaction at commit. The CLI reports the result and
attempts to write the final summary. The [Lean model](../HoiminOracle/HoiminOracle/WorkerSettlementRecoveryInterruptSchedulerFinalWrite.lean)
tracks what a collecting writer has accepted and whether the report
handler returned successfully.

| First failure on the final record | Bytes accepted | Handler succeeded |
| --- | --- | --- |
| Body after the event tag | JSON fragment | No |
| Newline | Complete JSON document without a newline | No |
| Record flush | Complete JSONL line | No |
| None | Complete JSONL line | Yes |

The shell then tries to flush stdout and stderr, even if the record
failed. When both explicit flushes fail, the returned error identifies
stdout. The comparison checks the order of errors from deferred execution
cleanup, the final capacity query, the record, the explicit flushes and
delivery cleanup. Later attempts to flush a diagnostic after cleanup
fall outside this sequence.

The earlier delivery model uses handler success for its report flag.
Lean proves that when the record flush fails, a reader can see a complete
line even though that flag is absent. Mapping the detailed errors back
to capacity, write, flush and cleanup preserves their order in the
earlier model. Both models agree on the session flags when execution
cleanup is clean or has a confirmed failure.
Deferred execution cleanup also blocks acknowledgement.

The [generator](../HoiminOracle/HoiminOracle/WorkerSettlementRecoveryInterruptSchedulerFinalWriteCases.lean)
covers every combination of the three execution cleanup results, capacity
query, four record outcomes, both explicit flushes and delivery cleanup.
It adds a rejected session commit only when the shell requests one.
Lean proves this coverage condition. The [388 histories](../HoiminOracle/corpus/worker-final-write.jsonl)
run each combination with and without a cancellation queued during
the candidate commit. Eight altered predictions check sensitivity.

The [CLI replay](../../crates/hoimin-cli/src/shell/tests/recovery_scheduler/final_write.rs)
checks 2,020 submitted transitions. In 380 histories it supplies two
withheld replies to a separate machine copy. Of the eight histories
that acknowledge output, four commit the incomplete run and four roll
back the close. The CLI retains exit code 2 or 130 in both cases.
No history saves the candidate. On resume, the test checks that the same
run executes that candidate again and that SQLite stores its result.

Each final delivery history starts a CLI session and a resume run with
real child processes. The tests admit up to two histories at a time
before starting their clocks. This bounds competition for host resources
while preserving the barriers, timeouts and assertions within each run.

The close failure fixture temporarily installs a deferred foreign key
and trigger. Keeping a read-only connection open while removing them
caused the resume preflight to report `session.open` on macOS. The test
closes the reader first so the writer can checkpoint the restored schema.
The model assumes a compatible database on resume, successful diagnostics
and no timeout during delivery. The byte observations apply to this
writer and give no guarantee about data reaching a remote reader.

```sh
(cd formal/HoiminOracle && lake exe generate_worker_settlement -- --check-final-write corpus/worker-final-write.jsonl)
(cd formal/HoiminOracle && lake exe generate_worker_settlement -- --sensitivity)
cargo test --locked -p hoimin-cli --lib shell::tests::recovery_scheduler::final_write::
```

### Waiting for the final JSONL record

The [delivery wait model](../HoiminOracle/HoiminOracle/WorkerSettlementRecoveryInterruptSchedulerDeliveryWait.lean)
starts after execution cleanup, with all executed results saved in a
fresh session. One blocking task writes the final JSONL record and
flushes that record. A second blocking task flushes stdout and stderr.
The driver can stop waiting for either task.

Lean relates the driver's cutoff to the report admission deadline. A
cancellation recorded before the run deadline starts grace at the request.
A later cancellation can win selection when both signals are ready, but
it keeps the deadline's cutoff. At the cutoff the model selects expiry
first. An active task retains the delivery child until it returns. Lean
proves the release condition for arbitrary finite sequences of report
admission events after abandonment. Starting another task cannot reclaim
or extend that ownership.

The [generator](../HoiminOracle/HoiminOracle/WorkerSettlementRecoveryInterruptSchedulerDeliveryWaitCases.lean)
covers five pause points, success and failure of the paused operation,
and two candidate limits. The seven schedules include normal delivery
and a release inside or after grace for cancellation, the run deadline
and cancellation just after the deadline. Lean proves that this set
covers the modeled combinations. CI checks eight altered predictions.

The [CLI test](../../crates/hoimin-cli/src/shell/tests/recovery_scheduler/final_write/wait.rs)
uses a barrier in the writer and advances the runtime clock. It compares
[140 histories](../HoiminOracle/corpus/worker-delivery-wait.jsonl) at
the pause, at CLI return and after the writer drops. A weak reference
observes the delivery child without prolonging its lifetime. The test
checks the execution and delivery directories separately. The latter
remains for later cleanup if the wait expires.

| Wait expired during | Histories | What can still happen after CLI return |
| --- | ---: | --- |
| Body or newline | 24 | In 12 cases the writer completes a line. The other 12 retain the fragment or unterminated document. |
| Record flush | 12 | The flush returns with the line already visible. No explicit flush task starts. |
| Explicit stdout or stderr flush | 24 | A pending stdout flush continues to stderr even when stdout fails. |

Lean proves exactly when the visible frame can change. Neither outcome
of the detached operation can close the session. The test checks the
database before and after release. A run with a candidate limit reports
the unexecuted candidates as `NotRun`. Only executed outcomes have rows
in SQLite. In all 70 limited histories the next invocation reuses the
saved results and executes the rest. Of 70 histories with all candidates
already executed, 50 resume without executing any candidate and 20 start
a new run after successful delivery and close.

The comparison assumes unchanged inputs, no archive, successful capacity
and cleanup checks before delivery, and no further timeout or commit
failure after a timely join. The barriers exercise both sides of grace.
Exact equality at a selection point is a property of the Lean model.
The test does not measure real scheduling latency or janitor progress.

```sh
(cd formal/HoiminOracle && lake exe generate_worker_settlement -- --check-delivery-wait corpus/worker-delivery-wait.jsonl)
(cd formal/HoiminOracle && lake exe generate_worker_settlement -- --sensitivity)
cargo test --locked -p hoimin-cli --lib shell::tests::recovery_scheduler::final_write::wait::
```

### Named archives and session completion

The [archive model](../HoiminOracle/HoiminOracle/WorkerSettlementRecoveryInterruptSchedulerArchive.lean)
starts with a vacant destination and a fresh SQLite session. It relates
the live writer to the delivery wait model above. The archive consumes
stdout. A failed stderr flush prevents acknowledgement of the report,
but the archive can still contain every byte of stdout. A destination
collision after the run starts can prevent publication even after
SQLite has closed the session. Lean proves the conditions for each
outcome and shows that the collision leaves the resume decision intact.

The [CLI test](../../crates/hoimin-cli/src/shell/tests/recovery_scheduler/final_write/wait/archive.rs)
pauses the live writer, introduces a competing file in half of the
[264 histories](../HoiminOracle/corpus/worker-archive.jsonl) and checks
the destination again after the writer settles. The schedules cover
normal delivery, cancellation, the deadline and cancellation just
after the deadline. They vary the candidate limit and include failed
writes, flushes, capacity checks, delivery cleanup and session commits.
In 120 histories the writer outlives the CLI wait.

| SQLite session | Archive published | Archive absent or competitor preserved |
| --- | ---: | ---: |
| Closed | 4 | 12 |
| Open | 16 | 232 |

A closed session may still have candidates left to execute. The test
reads the saved outcomes and resumes each run with unchanged inputs.
It also decodes every published archive, compares it byte for byte with
stdout and passes it through the progress reader.

### Archive receipts after session close

The [receipt model](../HoiminOracle/HoiminOracle/WorkerSettlementRecoveryInterruptSchedulerReceipt.lean)
starts once SQLite has accepted or rejected the request to finish.
The [replay](../../crates/hoimin-cli/src/shell/tests/recovery_scheduler/final_write/wait/archive/receipt.rs)
pauses a blocking read, a direct installation or an exclusive rename
that will report an unsupported operation. It varies
cancellation, release before or after the wait cutoff, a destination
collision, the candidate limit and the SQLite commit. Lean proves
coverage of the [96 combinations](../HoiminOracle/corpus/worker-receipt.jsonl).
The 32 rename fallback cases run on Linux and macOS.

Stopping during readback prevents a later installation. When the
direct installation has already been admitted, a timely success preserves
the run result even after cancellation. The test observes the stage and
SQLite at the pause, at return and after settlement, then checks resume.
It compares the worker's actual save result separately from the result
returned to the waiter.

Within these 96 histories, Lean proves exactly when the stored session
state, shell result and internal waiter result determine eventual publication
(`confirmed_iff_known`). Every unconfirmed result admits two histories
with identical observations. The direct installation succeeds at a
vacant destination in one. The stopped retry leaves the same destination
vacant in the other. This holds for either commit outcome, either
candidate limit and either cancellation setting. The internal waiter
result can carry more information than stderr when grace expires.

In 32 histories the wait expires with installation unconfirmed.

| Admitted operation | Later publication | Destination collision | Retry denied |
| --- | ---: | ---: | ---: |
| Direct installation | 8 | 8 | 0 |
| Unsupported exclusive rename | 0 | 0 | 16 |

If the exclusive rename returns `ENOSYS`, the worker clears the attempt
flag and requests permission to create a hard link. Lean proves that
the retry needs an open gate and a time strictly before the deadline.
Once both the stop and the failed rename have occurred, in either order,
no finite sequence of further requests can reopen the gate. Even if a
competing file has appeared, these workers return a timeout before
attempting the hard link.

Rows 9 and 41 first exposed a mismatch. With a rejected commit and no
cancellation, combining the numeric run and archive results predicted
exit 2. The shell returned a shutdown grace error and deferred workspace
cleanup. The failed commit had started the same grace period that
limited the archive wait. The replay now checks both the original
archive result and the shell result after resource close. When that
window expires the shell cannot print the archive diagnostic. A recorded
interrupt still takes precedence and returns 130.

The timing proof assumes positive grace, a failure at least one grace
period before the run deadline and cancellation no earlier than the
failure. The schedules assume ordinary stage cleanup and no independent
filesystem failures or worker panics. The direct cases assume that the
file system supports the first installation method.
The barriers establish an ordering without measuring scheduler latency.

### Report graphs and CLI observations

The [publication](../HoiminOracle/HoiminOracle/ReportPublication.lean),
[staging](../HoiminOracle/HoiminOracle/ReportStaging.lean) and
[export](../HoiminOracle/HoiminOracle/ReportExport.lean) machines give
executable Lean transitions for the three Quint models. They separate
validation of the exact file, ownership of the compressed bytes and the
point when the caller stops waiting.

The [proofs](../HoiminOracle/HoiminOracle/ReportExportProofs.lean) include
a bound for every finite sequence of enabled staging actions from the
empty ledger. Decoded bytes stay within the decoded limit. Staged,
pending and published bytes together stay within the stored limit.
A reservation needs both the shared ownership allowance and the sampled
destination reserve. Settlement charges the written prefix. Publication
requires the checked phase, a vacant destination, the expected file and
a successful operation. Publication transfers the staged bytes without
changing an earlier unconfirmed result. A cutoff during private cleanup
preserves the worker's output, alias and charge. These theorems are about the
Lean transitions. The staging proofs quantify over arbitrary natural
byte counts and limits.

#### Exhaustive finite comparison

The [graph audit](../HoiminOracle/HoiminOracle/ReportExportAudit.lean)
explores from the initial state until all successors are accounted for.
It fails if the work queue exceeds 10,000 states, a safety or transition
check fails, a terminal state is unexpected, or the graph has a cycle.
The longest path counts transitions, including any settlement after
return. The search depth counts the initial state as level one.

| Quint model | States | Enabled actions across states | Distinct edges | Search depth | Longest path |
| --- | ---: | ---: | ---: | ---: | ---: |
| ReportPublication | 1,355 | 1,953 | 1,885 | 11 | 10 |
| ReportStagingBudget | 176 | 556 | 364 | 8 | 11 |
| ReportExport | 4,233 | 7,902 | 7,422 | 19 | 19 |

Publication uses five report values and 31 action choices per state.
Staging uses 24 choices with byte counts 1, 2 and 4, five capacity
samples, decoded and stored limits of 3, an owned limit of 6 and a
reserve of 2. Export uses 35 choices, two report values, unit writes
and limits of 2, 2, 5 and 2 respectively. It starts after admission to
an unoccupied destination. The graph covers the ordinary `step`
relations. Route admission and deliberately broken variants have
separate Quint tests.

The [TLC comparison](../HoiminOracle/HoiminOracle/ReportExportTLC.lean)
reads fresh DOT dumps. It matches the initial marking, each complete
state label and every outgoing target with its multiplicity. State
fingerprints identify endpoints within one dump. The audit uses the
[shared encoding](../HoiminOracle/HoiminOracle/ReportExportWire.lean)
to match values across models. It compares the transition relation,
without assuming that each edge uniquely identifies an action.
Swapping two targets preserves every node's incoming and outgoing
counts. The checker must reject this change in each graph.

An initial comparison counted 4,501 generated staging states against
TLC's 4,981, including the initial state. For a failed one-byte write
with one byte reserved, both alternatives in the settlement guard
hold. The dump contains 30 copies of that edge at each of 32 sources
instead of the 15 from the independent sample and byte choices alone.
Counting both alternatives accounts for all 480 extra occurrences.
This changes the comparison count only.

The [history replay](../HoiminOracle/HoiminOracle/ReportExportITF.lean)
checks 194 complete rows and 170 transitions in 24 committed ITF files.
A transition must have an enabled witness from the computed predecessor.
Twelve named schedules also require their prescribed actions. The checker
rejects sixteen modified fields, a skipped first transition in eleven named
schedules, and a full settlement substituted for the named failed
prefix. The full settlement remains legal in the general machine.
Likewise, two successive one-byte feeds can reach the same state as
a single two-byte feed.

#### Relating export to the CLI

The [receipt correspondence](../HoiminOracle/HoiminOracle/ReportExportReceipts.lean)
constructs an enabled export schedule for every trial in the
[96-row corpus](../HoiminOracle/corpus/worker-receipt.jsonl).
Lean checks the finite domain in the kernel. The theorem
`projected_exit` establishes the final publication bit, the shell result
after applying the session and interruption rules, and exactly when
the standalone command or unconfirmed status already equals that result.

| Observation | Mode | Evidence and scope |
| --- | --- | --- |
| State graph and histories | `model-only` | The three finite Quint graphs and their complete ITF rows agree with Lean. |
| Stage and publication | `internal-fixture` | The [Rust replay](../../crates/hoimin-cli/src/shell/tests/recovery_scheduler/final_write/wait/archive/receipt.rs) pauses the worker, observes its reply and checks the actual files and decoded report. One model unit stands for the frame. |
| Session, cancellation and return | `internal-fixture` | The [shell](../../crates/hoimin-cli/src/shell.rs) exposes the waiter result to tests. The replay controls SQLite commit rejection and cancellation and observes stderr, the shell result and resume. |

The standalone result agrees directly in 64 trials. The other 32
exercise inputs that the publication protocol alone does not receive.
Each example below is a one-based row of the same Rust replay.

| Additional shell input | Trials | Example | Standalone result | Shell result |
| --- | ---: | --- | --- | --- |
| Failed commit consumed the grace window while waiting | 12 | Row 9, paused read | 4 | Shutdown grace error |
| Failed commit before timely publication | 8 | Row 1, limited run | 4 | 2 |
| Interrupt during an admitted installation that fails in time | 12 | Row 53, competitor at destination | 2 | 130 |

The combined prediction matches all 96 tested results. The protocol
treats an unsupported rename followed by a refused retry as a failed
installation. It cannot distinguish the retry's operating system error.
A competitor arriving after a stopped read lies outside the finished
publication protocol. Rust checks its bytes separately. These tests
assume ordinary stage cleanup and the timing conditions above. They
give no general guarantee for real scheduler delays, filesystem
behavior or arbitrary Rust executions.

#### Reproduction

Use the repository Lean toolchain, Node 26, Python and a Java runtime
as in CI. The [graph script](check-report-graphs.sh) uses the project's
pinned Apalache installation. It limits each compile, TLC run and Lean
comparison to 20 seconds and 2,048 MiB of process-tree RSS. A local
run took 2.4 seconds and about 122 MiB for the graph comparison. The
largest observed Quint compile step used about 901 MiB. CI checks nine
altered archive predictions and eleven altered receipt predictions.

```sh
npm ci --prefix formal/quint --ignore-scripts --no-audit --no-fund
(cd formal/HoiminOracle && lake build generate_worker_settlement)
bash formal/quint/check-report-graphs.sh
(cd formal/HoiminOracle && lake exe generate_worker_settlement -- --check-archive corpus/worker-archive.jsonl)
(cd formal/HoiminOracle && lake exe generate_worker_settlement -- --check-receipt corpus/worker-receipt.jsonl)
(cd formal/HoiminOracle && lake exe generate_worker_settlement -- --check-quint ../quint/traces)
(cd formal/HoiminOracle && lake exe generate_worker_settlement -- --sensitivity)
cargo test --locked -p hoimin-cli --lib shell::tests::recovery_scheduler::final_write::wait::archive::
```

### Archive cleanup after installation

The worker can finish publishing a report before the waiter receives
its result. The [cleanup model](../HoiminOracle/HoiminOracle/ReportCleanup.lean)
starts after a rename or a hard link attempt, including a collision. In
[archive.rs](../../crates/hoimin-cli/src/report/archive.rs),
`ArchiveOutput::finish` records the explicit cleanup result. If that
unlink fails, `Stage::drop` tries again before the worker sends its reply.
The reply keeps the first error even when the second unlink succeeds.

Lean proves `accounting` for any frame size and any finite sequence of
unlink outcomes. The sum of released and charged bytes stays equal to
the original size. Only an unpublished frame with a surviving private
name remains charged. For the two actual attempts, `indistinguishable`
shows that the worker reply, waiter diagnostics and printed diagnostics
can agree even when the final private names differ. Rows 33 and 65 of
the [corpus](../HoiminOracle/corpus/worker-cleanup.jsonl) demonstrate
this with a published file. Row 69 preserves a competing file and
keeps the entire private frame charged after both unlinks fail.

Two theorems characterize what can be inferred in this domain without
examining the filesystem. Given the stored session, shell result, waiter
result and both sets of diagnostic codes, `publication_known` proves that
publication is determined exactly when the receipt arrived in time.
If the worker reports only success or failure for each of save and cleanup,
`private_name_known` proves that the fate of the private name is determined
exactly when the explicit cleanup succeeded. Distinguishing a directory
error from an unlink error adds information, as shown below.

| Observation | Mode | Scope |
| --- | --- | --- |
| Worker and waiter projection | `model-only` | `Cases.projection` maps the pause, return and final state to enabled export transitions using one unit per frame. A remaining published alias maps to `retained`. A remaining unpublished frame maps to a failed stage still awaiting `discard`. |
| Files and accounting | `internal-fixture` | The [cleanup replay](../../crates/hoimin-cli/src/shell/tests/recovery_scheduler/final_write/wait/archive/receipt/cleanup.rs) runs a real exclusive rename or forces the hard link fallback on Linux and macOS. It checks competing bytes, device, inode, link count, directory contents and the external charge. |
| Waiter and session | `internal-fixture` | The [shared replay](../../crates/hoimin-cli/src/shell/tests/recovery_scheduler/final_write/wait/archive/receipt.rs) checks the worker reply, ordered archive diagnostics, stderr, shell result, SQLite state, decoded frames and resume. |

The [generator](../HoiminOracle/HoiminOracle/ReportCleanupCases.lean)
crosses eleven schedules with the same 32 combinations of cancellation,
cutoff, competition, candidate limit and commit as a direct install.
The first 160 trials pause a file unlink. Three schedules pause the first
unlink and cover success, recovery on retry and two failures. Two pause
the retry and cover both outcomes.
In 64 histories the private name survives. Half are aliases of published
files. The other 32 keep the full charge.

In 80 histories the waiter returns `report.archive.install_unconfirmed`
while an unlink is paused. In 40 of these the report is already readable
at the requested path. In the other 40 the competitor is still there.
As with the earlier receipt trials, exhausted grace can suppress stderr.
A timely receipt reports `cleanup_failed` after any `save_failed` without
changing the save result or the exit code.

The export graph distinguishes `stopWaiting` during installation from
`stopDuringCleanup` after a successful link or a collision. The latter
adds 48 distinct edges to states that could already be reached by
stopping the wait before installation settled. Lean checks that the
same export schedule explains the observed stage and the waiter's
result for every trial. The shell projection applies SQLite and grace
rules to that result. The graph collapses a failed unlink followed by
a retry into one cleanup outcome. The Lean cleanup model distinguishes
the two attempts and predicts the ordered diagnostics. For the fixed
[alias](traces/report_export_aliasCutoffStep_0.itf.json) and
[collision](traces/report_export_collisionCutoffStep_0.itf.json)
histories, Lean compares the final three complete states against the
pause, return and settlement projected from the corresponding CLI trial.

#### Directory removal

The remaining 192 trials pause `remove_open_dir`. They use a direct
rename, a hard link fallback or a fallback followed by a successful
unlink retry in `Drop`. Each route runs with an empty directory and with
an unrelated file inserted during the pause. The test checks the exact
directory contents. The unrelated file makes the OS refuse removal.

The private report name is gone and the charge is zero at the pause,
including when the destination contained a competing file. The export
graph records a cutoff at this point with `stopDuringRemoval`. It adds
36 edges without adding states. Lean checks the final two states in
the [fixed rename trace](traces/report_export_removalCutoffStep_0.itf.json)
against the pause and return. Directory removal leaves the exported
file state unchanged. The separate cleanup model tracks the directory
and its handle.

| First cleanup result | Directory gone | Directory retained |
| --- | ---: | ---: |
| Success | 64 | 0 |
| Directory removal failed | 0 | 64 |
| Unlink failed and the retry succeeded | 32 | 32 |

`directory_wait` proves that the worker has taken the handle before
the removal answers. `spent` proves that after a directory error no
finite sequence of further cleanup attempts changes the state. A Rust
test removes the obstructing file before dropping the stage and verifies
that the empty directory remains.

Across all 352 trials, `possible_iff` characterizes the final contents
using the stored session, shell result, waiter response and diagnostic
codes. Without `cleanup_failed` or `install_unconfirmed` in the waiter's
codes, both names are gone. Otherwise every such observation admits
all three outcomes. Neither name survives in one, only the directory
survives in another, and the directory still contains the private report
in the third. These observations exclude the OS error message and any
later inspection of the directory. Stderr alone may omit a waiter code.

With access to the worker's error, `residue_known` proves when the failed
operation determines which names survive. A directory error leaves only the
directory, and a success leaves neither name. An unlink error allows
all three outcomes. Rows 33, 65 and 321 illustrate a successful retry,
two failed unlinks and a successful retry followed by a directory error.
All three carry the original unlink error. A waiter that stops early
cannot see that detail. In 96 of the directory trials it returns
`install_unconfirmed` with the private report already gone.

The tests assume a valid frame and successful accounting operations.
They exclude crashes, later reclamation and competing filesystem
changes beyond the modeled entries. CI checks the generated corpus and
eleven altered predictions. Local guarded builds with dependencies
ready took 2.4 and 11.3 seconds for the cleanup model and cases, with a
peak of 868 MiB of process-tree RSS.

```sh
(cd formal/HoiminOracle && lake build generate_worker_settlement)
(cd formal/HoiminOracle && lake exe generate_worker_settlement -- --check-cleanup corpus/worker-cleanup.jsonl)
(cd formal/HoiminOracle && lake exe generate_worker_settlement -- --sensitivity)
cargo test --locked -p hoimin-cli --lib shell::tests::recovery_scheduler::final_write::wait::archive::receipt::
```

## Session process results

`ProcessResult` starts with one running session candidate. It models
successful and unsuccessful exits, process timeout, memory exhaustion,
process-count exhaustion, and cancelled process termination. With complete
output, the last two classify as `ProcessLimit` and `NotRun` and yield exit
status 4 once counted. An output-close timeout classifies any termination as
`Error`, retains the termination, and adds an output diagnostic. The replay
uses the zero-count fallback spool reference for these cases. The negative
model classifies with the process termination alone.

One matching persistence acknowledgement records the result. A cancellation
of the run during persistence or finish reporting preserves the classified
result exactly once and yields exit status 130. A callback for a retired
persistence request returns the retired-effect error.

Fifteen ITF histories compare persisted and reported evidence, bad run and
candidate IDs, retired or duplicate acknowledgements, summary counts, and
exit status through public transitions. They end at pending pre-report
verification. Persistence is represented by its request and acknowledgement.
The Rust replay then acknowledges verification and cleanup, comparing the
emitted final report and the session finish request with the terminal model
state before acknowledging session completion.

```sh
cargo test --locked -p hoimin-core --test machine quint_worker_failure
cargo test --locked -p hoimin-core --test machine quint_process_result
```

## Original integrity acknowledgements

`IntegrityCheckpointProtocol` requires the post-materialization
checkpoint before the baseline and the pre-report checkpoint before
cleanup. After a mismatched callback, the replay uses the retained input
state to send a corrected reply. A deadline while waiting for pre-report verification
retires that request and issues a replacement. A verification failure
emits the original-change diagnostic. The negative model accepts an
unrelated checkpoint before cleanup.

Seven histories reach both checkpoints through public Rust transitions.
Two histories reproduced premature cleanup before the pre-report guard
was added. They now require the same phase error used at the
post-materialization checkpoint and compare duplicate and retired
callback errors.

## Session finish acknowledgements

`SessionFinishAck` starts at the final report of a clean or incomplete
session. A report delivery failure terminates without closing the
session. A successful report acknowledgement issues the finish request.
The finish acknowledgement must identify the same run and carry its
requested completion flag. A mismatched callback returns
`machine.session.finish_mismatch`, and a callback for a consumed request
returns the duplicate-effect error. A generic finish failure remains
terminal with an infrastructure error. Deadline requests leave the
pending report or finish unchanged.

Ten histories compare the final report, finish request, callback decisions
and exit status through public Rust transitions. The model represents
SQLite operations by their acknowledgements. Durable storage is exercised
by the SQLite suite above.

```sh
cargo test --locked -p hoimin-core --test machine quint_integrity
cargo test --locked -p hoimin-core --test machine quint_finish_ack
```

## Session worker shutdown observation

`session_worker_close.qnt` models the last strong reference going away, the
run lock being released, and the test observer receiving the close signal.
`trustsWeakExpiryStep` lets the observer inspect the session before its lock
is released. The Rust fixtures pause the handler during destruction and
replay the histories with and without an owned run. The session dispatch,
finish and persistence fixtures wait for the same close signal before their
database readback. Lean proves that this signal implies lock release.

```sh
cargo test --locked -p hoimin-cli --lib session_close_waits_until_the_run_lock_is_released
(cd formal/HoiminOracle && lake build '+HoiminOracle.SessionWorkerCloseModel:o')
```

## Session startup

`SessionStartup` follows preflight in disabled, fresh, and resume modes.
Session load and begin require preflight fingerprint evidence and forward
it with the mutant budget. Resuming selects the saved run ID, and fresh
fallback preserves the selection reason in the run-start header. The
header acknowledgement releases worker creation. A deadline or session
I/O failure during a session request preserves the run-start header before
verification or a failure diagnostic. The negative model creates a
worker on resume before the header is acknowledged.

Ten histories compare the requests and report provenance, the copy
handoff, and errors on missing fingerprints or late or duplicate session
replies.

## Workspace copy preflight

`CopyPreflight` models two configured workers and a 20-byte workspace
copy budget. It accepts zero bytes and exact-budget measurements,
checks aggregate arithmetic and overflow, and requires the preflight
worker count to match the configuration before emitting a run-start
header, loading a session, or starting a new one. The negative model
proceeds after receiving a smaller worker count.

Eight histories replay the public machine with sessions disabled, fresh,
or resumed. They check exact errors and corrected replies, and verify
that both creation requests carry the original preflight ID and the
same aggregate allowance. The overflow representative sends two
workers each reporting `u64::MAX` bytes.

## Workspace worker acknowledgements

`WorkerGrant` starts with two worker creation requests that share a
copy reservation. Post-materialization verification requires matching
effect, worker and reservation IDs for both workers. Either worker can
complete first. A failure or deadline retires the outstanding siblings
and leads to a diagnostic or pre-report verification. The negative model
accepts a worker completion for a different reservation.

Nine histories compare the original preflight ID and allowance in both
requests, pending and retired IDs, and exact completion errors. The
wrong-reservation history originally advanced to materialization
verification and now checks `machine.worker.reservation_mismatch`.

```sh
cargo test --locked -p hoimin-core --test machine quint_session_startup
cargo test --locked -p hoimin-core --test machine quint_copy_preflight
cargo test --locked -p hoimin-core --test machine quint_worker_grant
```

## Active workers and Quint Connect

`Workers` and `WorkersSession` model
two workers and two
already-loaded candidates, reached only through public setup transitions.
They cover apply, start acknowledgement, execution, persistence, finish
acknowledgement, reset, spool EOF and finalization. Results include Killed, Survived and Timeout;
a stopped unexecuted candidate becomes NotRun. The negative model double-counts
an executed result while draining it after stop.

`reverseStep` completes worker 1 before worker 0. `completedStopStep` stops while
a completed result awaits persistence or output acknowledgement. `startStopStep`
and `runningStopStep` stop before start acknowledgement and during execution.
`timeoutStep` carries a process timeout through normal finalization with exit
code 4 and an incomplete report. `timeoutStopStep` cancels after that result
arrives and checks that the timeout survives draining and counts once. With a
session, cancellation can arrive before the timeout's persistence acknowledgement.
The 24-transition scenario bound lets each schedule reach session completion;
fixture tests require that terminal state. Other models retain their existing
scenario bounds.

Lean's [worker model](../HoiminOracle/HoiminOracle/WorkerSettlement.lean)
separates execution, successful persistence, summary counts and output
acknowledgements. A stop while a save is pending counts the completed process
once and leaves the save unacknowledged. The
[lifecycle proof](../HoiminOracle/HoiminOracle/WorkerSettlementLifecycle.lean)
replays each worker's transitions in an isolated `ResultLifecycle` instance
with one fresh candidate. It covers all six execution outcomes, including
out-of-memory, process-limit and error results.

The [team proof](../HoiminOracle/HoiminOracle/WorkerSettlementTeamProofs.lean)
allows arbitrary interleavings and worker counts with one already-loaded
candidate per worker. At finalization each candidate has exactly one start,
one count and one matching finish. After a stop in active mode,
[`bounded_shutdown`](../HoiminOracle/HoiminOracle/WorkerSettlementProgress.lean)
proves that successful replies to the pending requests reach completion in
at most `2 * jobs + 6` replies. Each worker needs at most two output
acknowledgements. The remaining six cover a disk diagnostic, EOF, verification,
cleanup, final reporting and session close. The bound assumes no further
interrupts or failures and gives no wall-clock guarantee.

The [Lean trace checker](../HoiminOracle/HoiminOracle/WorkerSettlementITF.lean)
recomputes all states in 22 committed Quint histories (286 transitions).
Eight corrupted controls exercise counting, timeouts, queue order, synthetic
starts, diagnostic timing and cancellation precedence. The
[graph generator](../HoiminOracle/HoiminOracle/Cli/WorkerSettlementAuditMain.lean) explores
both session settings with two workers, ordinary dispatch, three process
outcomes and EOF on the next read. Its command table also includes completion
probes and disk measurements during cleanup. The Rust test compares 8,245
edges across 3,138 states, including public pending effects, summary counts,
output acknowledgements, rejection classes and exit codes. It checks the
exact reply count for each of the 1,539 active stops. Each Lean state has
one representative Rust history for outgoing edges. This leaves other
histories reaching the same state and runs with additional candidates
outside the graph check.

```sh
(cd formal/HoiminOracle && lake exe generate_worker_settlement -- --check-quint ../quint/traces)
(cd formal/HoiminOracle && lake exe generate_worker_settlement -- --check corpus/worker-settlement.jsonl)
(cd formal/HoiminOracle && lake exe generate_worker_settlement -- --sensitivity)
cargo test --locked -p hoimin-core --test quint_workers lean_worker_settlement
```

### Worker reuse and unread candidates

The [stream model](../HoiminOracle/HoiminOracle/WorkerSettlementStream.lean)
starts when analysis supplies a spool with a known record count. An empty
spool goes directly to verification. Otherwise, each successful read adds
one permanent journal at the candidate's position in the spool. Resetting
a worker frees its physical slot for another read. A read already in flight
keeps its slot even if a lower-numbered worker becomes available.

The [ownership proof](../HoiminOracle/HoiminOracle/WorkerSettlementOwnership.lean)
allows at most one outstanding sequential read and one owner of each
candidate. [Stream accounting](../HoiminOracle/HoiminOracle/WorkerSettlementStreamProofs.lean)
requires a journal for every candidate in a completed run. Each journal
records one acknowledged start, one count and one matching finish.
The [history proof](../HoiminOracle/HoiminOracle/WorkerSettlementHistory.lean)
shows that each transition only appends to the existing journals. In every
completed continuation, a previously accepted process result appears in
the count and finish for its original candidate.

After a stop, the machine reports the unfinished loaded candidates in
sequence order. It then reads the rest on worker zero and reports each as
`NotRun`. The [shutdown proof](../HoiminOracle/HoiminOracle/WorkerSettlementStreamProgress.lean)
adds three replies per unread candidate to the cost for the loaded prefix.
With successful replies and no further interruptions, completion takes at
most `3 * total + 6` replies. The proof allows arbitrary worker and candidate
counts. It assumes ordinary selection and a faithful sequential spool.

The [admission proof](../HoiminOracle/HoiminOracle/WorkerSettlementPolicy.lean)
places the mutant cap before session lookup. Even a reused result takes
one position. Candidates beyond the cap receive no lookup, execution or
save and finish as `NotRun`. The graph marks an otherwise successful run
incomplete when a further candidate arrives beyond the cap. Reaching the
cap exactly leaves that run complete.

A lookup accepted before a stop can install a killed or survived result.
Its journal retains the hit through shutdown without execution or a new
save. An outstanding lookup at the stop contributes no hit. The
[session proof](../HoiminOracle/HoiminOracle/WorkerSettlementSession.lean)
assumes a successful lookup matching the plan and an unchanged session
snapshot. A valid write for the same run and mutant then fails as a
duplicate exactly for reusable rows. An absent or inconclusive row permits
the write. The Rust stream tests supply lookup replies directly.

The [stream graph](../HoiminOracle/HoiminOracle/WorkerSettlementStreamGraph.lean)
covers worker and candidate counts (1, 4), (2, 0), (2, 3), (2, 4), (3, 2)
and (3, 4), with and without a session. Nine additional configurations
cover absent rows, all seven stored statuses, mixtures of hits and misses,
and the cap boundaries. Process outcomes cycle through Killed, Survived
and Timeout by candidate position. The
[Rust replay](../../crates/hoimin-core/tests/lean_worker_stream.rs) compares
public requests, summaries and exit codes for 37,063 replies and 22,833
active stops across 26,720 states. It uses one incoming history per state
to explore the next replies. Every stopped machine also runs to completion
and checks the exact predicted reply count. Additional checks reject late
callbacks, old process completions and stale lookup results after worker
reuse. Six single-worker cancellations also test the resumed candidate
handoff with zero or two unread candidates. They check the remaining reply
count and retry the retired lookup, start or finish after session close.

```sh
(cd formal/HoiminOracle && lake exe generate_worker_settlement -- --check-stream corpus/worker-stream.jsonl)
cargo test --locked -p hoimin-core --test lean_worker_stream
```

### Live worker checks

The public driver journals requests, typed callbacks, completed results and
acknowledged outputs. Counts are derived from that history rather than updating
a mirror of production counters. Retired and duplicate probes replay real typed
callbacks, preferring late process/persistence responses. PBT expands to one
through four workers and 256 histories of up to 95 generated commands. Fuzz
uses the same driver with up to 128 commands. Successful replies are appended
after each schedule to check recovery progress under that explicit assumption.

[Quint Connect 0.1.2](https://docs.rs/quint-connect/0.1.2/quint_connect/) is pinned
in the separate `formal/quint/connect` verification workspace. Its `Driver` calls
the same public implementation driver and its `State` compares the same observable
`Snapshot`; state checking is enabled. A typed `dispatch` sum supplies action names
and arguments through `Config.nondet`, including composed scenario actions.
The library generates fresh ITF traces at test time and checks each state against
real Rust behavior. Live PBT generates seeds (four traces per seed); the separate
command PBT shrinks command histories. A semantic negative control skips a real
apply response and must fail with a state-invariant error.

```sh
cargo test --locked -p hoimin-core --test quint_workers --test workers_model
python tools/verify_quint_connect.py
mkdir -p fuzz/corpus/run_workers
cargo +nightly-2026-12-27 fuzz run run_workers \
  fuzz/corpus/run_workers fuzz/seeds/run_workers -- \
  -max_total_time=30 -max_len=4096 -timeout=5 -rss_limit_mb=1024
```

The live launcher adds the pinned Quint executable, TypeScript backend, Safety
invariant and existing 20-second/2048-MiB process-tree guard. Guard errors propagate;
timeouts cannot satisfy the semantic negative control. The launcher runs serially,
with contracts enabled, and has a five-minute outer limit. It requires POSIX
process monitoring. Ordinary workspace tests replay committed ITF without Node,
Java or the live crate. Product dependencies are unchanged.

`run_workers` input starts with session/worker-count bytes, then eleven-byte
commands (tag, worker, outcome, little-endian u64 disk reading). The outcome byte
can select an injected process timeout. Generated corpus
stays separate from seeds. This tests callback interleavings in the public state
machine. It does not prove Rust atomic memory ordering, actual subprocess behavior
or every OS thread interleaving. TLC's exhaustive result applies to the bounded
abstract model; Rust correspondence is established by the separate replay tests.

See the [design](../../docs/development/work/quint-active-workers/design.md),
[plan](../../docs/development/work/quint-active-workers/plan.md), and
[review evidence](../../docs/development/work/quint-active-workers/review.md).

At long build/verification boundaries, check free space and clean build artifacts
once Cargo, rustc and fuzz processes have stopped. The development workflow uses
periodic `cargo clean`; sources, lockfiles, seeds, fixed ITF and verification logs
remain available:

```sh
cargo clean
cargo clean --manifest-path fuzz/Cargo.toml
```

## Reduce saved-plan snapshot

`reduce_plan_snapshot.qnt` models one preparation starting with a valid plan at
the supplied path. Capture, rediscovery, and handoff are separate transitions.
The path can be replaced by a distinct plan or removed after capture. A failed
validation has no handoff. The replacement and removal histories each reach
handoff in four transitions. `reopenStep` violates `Safety` when handoff uses
the replacement instead of the checked snapshot.

The Rust replays use an internal rediscovery hook and real files. They compare
the selected descriptors, normalized execution configuration, and BLAKE3 hash
against the prepared snapshot specified by the ITF. Before the fix, replacing
the path supplied the replacement hash alongside the original configuration,
and removing the path caused preparation to fail. `plan::prepare_reduce_plan`
now validates and returns data from one bounded manifest read. The replay starts
after an initial plan is available and changes the path during rediscovery.
Operating-system behavior during the initial file read is outside the model.

Lean's `ReducePlanSnapshotModel` proves coherence for arbitrary lists of model
events and shows that a rejected snapshot stays rejected. It retains examples
for replacement, removal, and rejection, plus witnesses that detect reopening.
The examples are checked by the kernel. Quint checks sampled histories and Rust
checks the two controlled rediscovery schedules.

```sh
python tools/verify_quint.py --simulate-only
cargo test --locked -p hoimin-cli --lib quint_reduce_plan_snapshot_survives_path_changes
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReducePlanSnapshotModel:o')
```

## Shared capacity for process output

`shared_spool_reservations.qnt` follows two collectors sharing one run budget.
Admission adds unacknowledged growth to a fresh owned-byte reading. It also
subtracts the charges on the destination filesystem from the space available
for another write. Acknowledging a successful flush releases the pending
charge. A reservation dropped before any write can be submitted is
reconciled before the next capacity decision. An abandoned write keeps
its charge because bytes can still become visible after cancellation.
`forgetPendingStep` reproduces competing admissions that violate the
owned-byte limit, and `leakUnusedStep` leaves a discarded reservation charged.

Rust replays the histories against the shared budget, including an abandoned
write, a visible write with no acknowledgement, and collectors writing to
different filesystems. The Tokio fixture aborts a waiter before its blocking
worker returns a reservation. The worker's discarded result is reconciled
before another capacity check. A shell integration test starts two real collectors
whose combined output would exceed the run's limit. Lean's
`SharedSpoolReservationsModel` proves the
projections for bytes still pending, the conservation of the charge when
a successful flush becomes part of the visible file length, and that
reconciling an unused reservation credits only its own pending charge.

`disk_write_claims.qnt` lets up to four reservation slots interleave across two
filesystems. It follows the shared owned-byte bound and the pending bytes on
each destination separately, including reservations that charge just one of
the two limits. Directed histories cover batches of unused reservations,
a canceled reservation alongside a started write on the same destination,
and a write that becomes visible before completion. The
`forgetOtherClaimsStep` mutant drops every pending charge on the canceled
reservation's filesystem and fails the accounting invariant.

The Rust replay uses the budget's internal capacity fixture to supply
destination identities and free-space readings. Owned-byte samples come
from real temporary files. The replay compares admissions, refusal details,
the cached owned-byte bound, and pending totals after each operation.
The model treats each write's full growth as visible in one step and holds
unrelated disk usage fixed. Lean's
`reconciling_unused_preserves_every_remaining_charge` covers an arbitrary
queue of canceled reservations and any destination, given that the initial
totals include both the canceled and surviving charges.

```sh
cargo test --locked -p hoimin-cli --lib quint_shared_spools_preserve_unconfirmed_growth
cargo test --locked -p hoimin-cli --lib quint_disk_write_claims_reconcile_only_unused_charges
cargo test --locked -p hoimin-cli --lib aborted_waiter_releases_the_reservation_produced_by_its_worker
cargo test --locked -p hoimin-cli --lib shell_collectors_share_one_output_budget
(cd formal/HoiminOracle && lake build '+HoiminOracle.SharedSpoolReservationsModel:o')
```

## Reduce process output before the write

`reduce_spool_write_budget.qnt` projects the growth of the retained file for
one output chunk. A chunk can fill the remainder of the file and wrap, or
replace existing bytes once the ring is full. The collector charges only
the growth. A growing write requires sufficient aggregate owned capacity
and free space on the spool file's filesystem. Each admitted write flushes
before releasing its pending charge. The budget refreshes the owned measurement if the
conservative running bound reaches the limit.

The traces cover a partial wrap, a full ring, a chunk larger than the ring,
both strict capacity boundaries, and a failed measurement. `unguardedGrowthStep`
demonstrates the old overflow at the workspace boundary. Rust replays each
decision against a real ring file and tests a child that emits more than the
workspace can hold. Lean's `ReduceSpoolWriteBudgetModel` proves the projected
extent and composes the owned and free-space bounds under the sampled usage.

```sh
cargo test --locked -p hoimin-cli --lib quint_spool_write_budget_charges_only_growth
cargo test --locked -p hoimin-cli --lib output_growth_stops_before_exceeding_workspace_capacity
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceSpoolWriteBudgetModel:o')
```

## Partial writes to process output

[SpoolPartialWrite](../HoiminOracle/HoiminOracle/SpoolPartialWrite.lean)
models the seeks and writes around the ring. An oversized chunk
can skip its oldest bytes, seek beyond the end of the file and leave
a zero-filled gap. For example, with an empty three-byte ring and four
input bytes, the first accepted byte lands at offset one. The file
then measures two bytes and the reservation still covers three.
For any accepted prefix, Lean bounds the increase in file length by
the reserved growth. This preserves both strict limits under the
owned-byte and free-space assumptions used for admission.

[SpoolRingRefinement](../HoiminOracle/HoiminOracle/SpoolRingRefinement.lean)
proves that reading the physical ring from its logical cursor after
any sequence of successful chunks yields the newest retained bytes.
After a write error the logical model keeps the last confirmed bytes
and drains the remaining chunks. The file may already contain part
of the failed write.

[SpoolCursor](../HoiminOracle/HoiminOracle/SpoolCursor.lean) proves
that omitting a seek when the nonzero cursor is already aligned leaves
the next write at the required offset. A successful exact fill ends at
physical EOF with logical position zero. A write that wraps and fails
just before the second segment has already sought to zero. Rust records
every absolute seek and checks the shared descriptor offset after flushing.

The [generated table](../HoiminOracle/corpus/process-spool-partial.jsonl)
covers 88 inputs. For capacities zero through three it includes every
fill level and full-ring cursor, with next chunks up to twice capacity
plus one byte. Six larger cases exercise capacities eight and sixteen.
Rust runs each input to success and injects both an error and a dropped
future at each of 206 write boundaries and 38 flushes. The test flushes
previously accepted bytes before injecting the interruption, reads back
the real file and probes both budget limits for pending charges.

[SpoolAcknowledgement](../HoiminOracle/HoiminOracle/SpoolAcknowledgement.lean)
separates completion of the disk charge from delivery of the new cursor.
Dropping the waiter while the flush is pending leaves the charge in place.
After submission, a successful completion releases the charge even if
the waiter has gone away. The caller only updates its retained count
when it consumes the result. For each write that grows the file, Rust drops the waiter
in two more schedules, with completion queued or already finished. A
single blocking worker and a barrier enforce the order. These 76 schedules
bring the total to 652 executions. The replay assumes a stable visible
prefix and a working accounting lock. It does not check crash durability
or arbitrary kernel write ordering.

```sh
(cd formal/HoiminOracle && lake exe generate_process_output -- --check-spool-partial corpus/process-spool-partial.jsonl)
cargo test --locked -p hoimin-cli --lib interrupted_ring_writes_match_lean
```

## Process output ring finalization

`output_ring_finalization.qnt` models the two ranges separated by the ring
write cursor, their reversal, and the truncation marker. Its invariant checks
that each phase stays within the original file length and that the final
bytes match the newest retained output. `stagingCopyStep` reproduces the
temporary duplicate and exceeds the file budget.

The Rust replays cover a wrapped cursor, an aligned cursor, a retention limit
equal to the marker length, and zero retention. An additional regression runs
the collector across several blocks with a fixed 16 KiB workspace in memory.
Lean's `OutputRingFinalizationModel` proves the order of the retained bytes,
the result of replacing the prefix with the marker, and the bounds on each
pair of blocks written during a reversal.

```sh
cargo test --locked -p hoimin-cli --lib quint_truncated_output_matches_the_rotated_ring
cargo test --locked -p hoimin-cli --lib truncated_output_fits_in_its_spool_file
(cd formal/HoiminOracle && lake build '+HoiminOracle.OutputRingFinalizationModel:o')
```

### Reversal loop and interruption

[SpoolReversal](../HoiminOracle/HoiminOracle/SpoolReversal.lean) models
the two reads and two writes in each iteration. The block width is the
smaller of half the remaining range and half the scratch buffer. For
any positive block limit, the loop reverses exactly the selected range
and preserves the surrounding bytes. Every swap stays within the file.
Interrupting either write can leave duplicate bytes or a partially
reversed block. Lean proves that the file length stays unchanged even
then, including during the final marker write. On I/O failure the
collector propagates the error.

[SpoolFinalization](../HoiminOracle/HoiminOracle/SpoolFinalization.lean)
connects the three loops to the physical ring built from the input
chunks. It retains the old count-only decision as a counterexample.
At a scaled maximum and capacity of three, four bytes leave the counter
at three and the unrotated file at `[4, 2, 3]`. The strict owned limit
rules this case out for budgeted writes if the limit fits the counter
and the accounting bounds cover the spool's old extent. The current
collector also handles unbudgeted streams through a separate flag.

[SpoolReversalCases](../HoiminOracle/HoiminOracle/SpoolReversalCases.lean)
generates [86 transfer histories](../HoiminOracle/corpus/process-spool-reversal.jsonl).
The Rust test runs the production loop with a synchronous temporary file
behind the async interfaces. A single poll reaches the chosen boundary.
The test compares file contents after errors and dropped futures at
952 seeks, 626 read positions, 830 write positions and 86 final flushes.
Together with successful runs this gives 5,074 executions. The injection
controls which bytes are visible. It does not model kernel scheduling
or power loss. Another 258 calls use the Tokio finalizer with its usual
8 KiB blocks, checking each input at its original length and one byte
shorter or longer. Both mismatches must fail before any rearrangement.

```sh
(cd formal/HoiminOracle && lake exe generate_process_output -- --check-spool-reversal corpus/process-spool-reversal.jsonl)
cargo test --locked -p hoimin-cli --lib spool_reversal::
```

### Output counts at the 64-bit limit

[SpoolCounter](../HoiminOracle/HoiminOracle/SpoolCounter.lean) checks
the collector's truncation flag. Before adding a chunk to the saturated
count, the collector compares its length with the space remaining in
the ring. Once set, the flag stays true even across empty chunks. Under
successful I/O this gives the reference bytes for every finite ordered
stream at any representable capacity, including the counter maximum.

[SpoolWords](../HoiminOracle/HoiminOracle/SpoolWords.lean) implements the
counter, remaining space and cursor update with Lean `UInt64` operations.
The proof relates them to the mathematical byte total and the physical
ring. It covers the conditional subtraction used to avoid overflowing
the cursor sum. The finalization theorem uses the computed cursor and
truncation flag and assumes each individual chunk length fits in 64 bits.

The [72 histories](../HoiminOracle/corpus/process-spool-counter.jsonl)
use exact mathematical sums to predict 432 states. The generator checks
the word-sized model against every prediction for counts, cursor and
flag. Rust replays the increments with the collector's actual counter
and checks what reaches the sink at every prefix. Thirteen states need
truncation even though the saturated observed and retained counts agree.
This is an arithmetic test with a recording sink. It never allocates
the corresponding giant streams or assumes a host can store such files.

[SpoolPartitions](../HoiminOracle/HoiminOracle/SpoolPartitions.lean)
proves that any increment can be replaced by nonempty reads of at most
8 KiB without changing the state after that increment. In particular,
a sequence of such lengths totaling `u64::MAX` and the same sequence
followed by one byte yield identical saturated counts at maximum capacity.
Only the second sequence requires truncation. This witness concerns
receive lengths and makes no assumption about host storage.

The output reference still stores the two counts and the spool token.
Both counts reach the maximum in 21 states. At this boundary an exact
fill and a longer stream produce the same counts. Lean proves these
are the only ambiguous counts. Rust checks the baseline diagnostic
label for every state, including `truncated=unknown` at that boundary.

```sh
(cd formal/HoiminOracle && lake exe generate_process_output -- --check-spool-counter corpus/process-spool-counter.jsonl)
cargo test --locked -p hoimin-cli --lib spool_counter::
cargo test --locked -p hoimin-cli --test baseline_output --test process_handler
```

### Baseline output decoding

The CLI reports the offset of the first **raw byte** in each diagnostic.
A replacement character may stand for several bytes. Escaping a control
character may add several visible characters. Neither changes the offset.

[BaselineDecoder](../HoiminOracle/HoiminOracle/BaselineDecoder.lean)
models lossy UTF-8 decoding. At most three bytes wait for a continuation.
A bad continuation ends the previous sequence and starts a new attempt
with that same byte. [BaselineStream](../HoiminOracle/HoiminOracle/BaselineStream.lean)
proves that complete reads cover the retained bytes exactly once and
produce the same text for every partition. An incomplete final sequence
produces one replacement character when the declared length is reached.
An earlier file end signals a read error. The emitted prefix stays valid
for every extension of the pending bytes.

[BaselineLoop](../HoiminOracle/HoiminOracle/BaselineLoop.lean) proves
that the 64-bit offset and remaining count implement that stream model
for nonempty reads of at most 16 KiB within the declared length. The
offset, pending length and unread count always sum to the retained length.
[BaselineUtf8](../HoiminOracle/HoiminOracle/BaselineUtf8.lean) proves that
every string encoded by Lean's `String.toUTF8` decodes to its original
scalars across arbitrary read boundaries.

[BaselineTerminal](../HoiminOracle/HoiminOracle/BaselineTerminal.lean)
connects successful spool finalization, including marker replacement,
to the concatenated diagnostic bodies. Of the C0 and C1 controls and
DEL, only LF and TAB pass through. Each body contains at most
`6 × (16384 + 3)` Unicode scalars. The bound excludes the header and
JSON serialization.

The [corpus](../HoiminOracle/corpus/baseline-output.jsonl) contains 548
schedules. It covers all 170 partitions of 27 short inputs with both
complete and premature endings, plus 208 groups probing every next byte
after 13 prefixes. The generator compares both Lean models. The Rust
[replay](../../crates/hoimin-cli/src/baseline_output/oracle.rs) checks
994 events, 12,345 two-part splits of complete inputs and the JSONL
delivered by the report handler. Both models and the Rust replay also
exercise premature endings with the maximum declared length. Rust
injects 340 read errors and 1,075 diagnostic write failures.

Rust checks every Unicode scalar and each proper nonempty prefix of
its encoding. A CLI regression spans the marker and a 16 KiB read
boundary.

#### UTF-8 validation and error recovery

[BaselineProbe](../HoiminOracle/HoiminOracle/BaselineProbe.lean)
models the lead-byte dispatch and continuation ranges in
`core::str::validations`. [BaselineValidate](../HoiminOracle/HoiminOracle/BaselineValidate.lean)
groups consecutive valid scalars before the first error.
[BaselinePrefix](../HoiminOracle/HoiminOracle/BaselinePrefix.lean)
proves that the run ending at `valid_up_to()` is the longest prefix
accepted by this validator. Revalidating that slice succeeds with the
same scalar values. This is the condition for the CLI's second
`from_utf8` call to succeed.

[BaselineLossy](../HoiminOracle/HoiminOracle/BaselineLossy.lean)
models the CLI retry loop. For a definite error it emits one replacement
and skips the reported one, two or three bytes. For an incomplete suffix
it waits unless the file has reached its declared length. For arbitrary
input, both EOF states yield the same text, consumed byte count and
remaining suffix as the byte-at-a-time decoder. The 64-bit loop uses the
retry algorithm directly. The generator compares the algorithms on each
read of all 548 schedules.

[BaselineTransitions](../HoiminOracle/HoiminOracle/BaselineTransitions.lean)
visits all 256 next bytes after the empty prefix and each of 17,651
incomplete scalar prefixes. The [table](../HoiminOracle/corpus/baseline-utf8.jsonl)
stores the 11 distinct rows. Starting at the last row, a positive
entry selects a one-based child row. Zero accepts a scalar in code point
order and a negative entry gives the negated error length.

The [Rust test](../../crates/hoimin-cli/src/baseline_output/oracle/utf8.rs)
expands all 4,518,912 decisions. It calls `std::str::from_utf8` directly
and after a fixed valid prefix, checking the scalar or both error fields.
It also runs the CLI retry loop with both EOF flags on all 3,389,197
definite errors. These checks exhaust single-scalar decisions. The proof
covers arbitrary sequences in Lean. The Rust library's optimized paths
and arbitrary sequences of asynchronous I/O events remain outside it.

```sh
(cd formal/HoiminOracle && lake exe generate_process_output -- --check-baseline corpus/baseline-output.jsonl)
(cd formal/HoiminOracle && lake exe generate_process_output -- --check-utf8 corpus/baseline-utf8.jsonl)
cargo test --locked -p hoimin-cli --lib baseline_output::oracle
cargo test --locked -p hoimin-cli --test baseline_output
```

#### Baseline delivery and cancellation

[BaselinePlan](../HoiminOracle/HoiminOracle/BaselinePlan.lean)
records the header, reads and body diagnostics from the 64-bit loop.
At any cut, the bytes covered by acknowledged bodies followed by the
pending buffer equal the bytes read. The buffer holds at most 16,387
bytes, and at most three when another read can begin.

[BaselineDelivery](../HoiminOracle/HoiminOracle/BaselineDelivery.lean)
distinguishes a queued operation, an active write, a partial JSONL line,
a line awaiting flush, and a worker that has returned before the driver
joins it. A line is visible once the writer has accepted its newline.
This definition gives no durability guarantee.

[BaselineCancellation](../HoiminOracle/HoiminOracle/BaselineCancellation.lean)
proves that for any finite action sequence the acknowledged bodies are
a prefix of the visible bodies, which are a prefix of the baseline
transcript. Cancelling the stream freezes its accepted reads and
acknowledgements. At most one more complete line can become visible.
Adding a pending poll has no effect. A successful schedule exists for
every complete legal input. No fairness assumption guarantees that a
blocked worker will return.

The [generator](../HoiminOracle/HoiminOracle/BaselineDeliveryCases.lean)
uses eight inputs from the byte corpus and the existing report admission
and recovery rules. The [Rust test](../../crates/hoimin-cli/src/baseline_output/oracle/delivery.rs)
replays [728 schedules](../HoiminOracle/corpus/baseline-delivery.jsonl)
with one blocking worker and controlled reads, writes and flushes.
It checks the JSONL messages, any one-byte fragment, read count, ownership
and final flush result. The four modes resume the wait, cancel the wait,
expire admission after cancellation, or drop the driver. In 134 of the
546 cancellation cases a further line arrives. These counts describe
the selected schedules and have no probabilistic interpretation.

The model starts after the file opens and ends at the return or
cancellation of `stream_reader`. It abstracts partial records by their
stage. It excludes OS read-ahead, the later read-error warning and
subsequent shell output.

```sh
(cd formal/HoiminOracle && lake exe generate_process_output -- --check-baseline-delivery corpus/baseline-delivery.jsonl)
cargo test --locked -p hoimin-cli --lib baseline_output::oracle::delivery
```

#### Baseline warnings and shell shutdown

[BaselineHandoff](../HoiminOracle/HoiminOracle/BaselineHandoff.lean)
follows the shell from spool lookup to the reply for `BaselineFinished`.
A successful baseline skips diagnostics. For other terminations, an
invalid token or missing file produces a read warning without a header.
After a successful open, a short read that ends before the retained
length produces a warning after the bodies already decoded.

The [proofs](../HoiminOracle/HoiminOracle/BaselineHandoffProofs.lean)
relate this ordering to the reader's operation list. The diagnostics
visible after the worker returns form a prefix of the planned list.
At most one more diagnostic can appear after the caller stops waiting.
An ordinary write or flush error on stderr can cut the list short
without changing the reply from stdout. Only the primary operation
can acknowledge the request. A visible line can still fail its flush.

The [effect test](../../crates/hoimin-cli/src/shell/tests/baseline_handoff.rs)
replays [198 cases](../HoiminOracle/corpus/baseline-handoff.jsonl)
from the [generator](../HoiminOracle/HoiminOracle/BaselineHandoffCases.lean)
through the shell using temporary files. The cases include all six
termination categories, eight spool inputs, failures on either channel
and paired I/O errors. They inject at most one fault per channel and
no fresh fault on the recovery flush. The test checks the request ID,
reply, output before and after the worker returns, and handler recovery.

[BaselineSerial](../HoiminOracle/HoiminOracle/BaselineSerial.lean)
separates a successful writer reply from the shell's decision to accept
it. For any diagnostic sequence, acceptance requires the primary reply
and a fresh time sample strictly before the cutoff. If the first sample
is in time, a delay of at least the remaining grace prevents acceptance.
The proofs use representable clock arithmetic. See
[shutdown budgets near the clock limit](#shutdown-budgets-near-the-clock-limit)
for the checked addition rule.

The [shell test](../../crates/hoimin-cli/src/shell/tests/baseline_handoff/serial.rs)
runs a child that writes one byte and exits with code 7. It pauses
writes and flushes at the header, body and primary event. The
[126 schedules](../HoiminOracle/corpus/baseline-serial.jsonl) cover six
normal runs and five stop conditions at each pause. For each stop, one
run holds the writer past expiry. In three others the writer returns
successfully and the shell checks the time before the cutoff, exactly
at it or one nanosecond later. The last two cases advance Tokio's paused
clock between the reply and the comparison.

The test matches the baseline request ID, accepted transitions, JSONL
records on both channels, final report acknowledgement and delivery
directory lifetime. Within grace the machine accepts the baseline
before the queued stop. Cancellation yields 130, the run deadline
leaves the baseline failure at 3 and a simulated disk reserve crossing
adds a diagnostic and yields 2. When cancellation and the deadline are
both ready, the cancellation event wins. If the first cancellation arrives
after the deadline, the shell uses the total timeout budget and reports
total timeout on expiry. Once grace expires, neither the baseline
acknowledgement nor the queued stop reaches the machine, even when
the entire baseline line is visible.

In 24 runs the first cancellation caller pauses after recording its
request before the deadline. A second caller publishes after the
deadline. The first caller remains paused until the shell returns.
The test reads the paused clock before the first call to calculate
its expected cutoff. With five seconds of grace the window has expired
when the shell observes the stop. With 120 seconds the test compares
the actual cutoff with the first timestamp plus grace. Both use the
cancellation cause because the first request predates the run deadline.

These runs assume one blocked writer, no session or archive, and
successful finalization when the output is accepted. They do not
exhaust OS schedules or prove that every Rust execution conforms.

```sh
(cd formal/HoiminOracle && lake exe generate_process_output -- --check-baseline-handoff corpus/baseline-handoff.jsonl)
(cd formal/HoiminOracle && lake exe generate_process_output -- --check-baseline-serial corpus/baseline-serial.jsonl)
cargo test --locked -p hoimin-cli --lib shell::tests::baseline_handoff
```

## Reduce execution-output copy

`reduce_artifact_copy.qnt` models one execution log. The runner admits the
retained byte count before the copy. The model separates the metadata check,
an optional size change, and the copy outcome. It uses lengths 0–3 and
retains five schedules for an exact-length copy, zero bytes, an initial
mismatch, growth after the check, and shrinkage after the check. The
`remeasureStep` control publishes three bytes after only two were admitted.

The Rust replays call `Artifacts::copy` on real temporary files. A test hook
resizes the opened source between the metadata check and transfer. Both
resizing cases used to publish the resized file. The transfer now uses the
admitted byte count and returns a distinct error for growth and shrinkage.
The replay checks the resulting file or its absence. It uses a writable
output directory and does not inject rollback failures or same-length edits.

Lean's `ReduceArtifactCopyModel` proves that a published length equals the
admitted length. It uses `SnapshotReadModel` to prove that the sum of chunks
delivered during a partial copy stays within the admitted length for any list
of read calls. A one-byte EOF probe may consume an extra source byte without
delivering it to the destination.

```sh
python tools/verify_quint.py --simulate-only
cargo test --locked -p hoimin-cli --lib quint_reduce_artifact_copy_uses_admitted_length
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceArtifactCopyModel:o')
```

## Reduce execution-output publication

`reduce_output_publication.qnt` follows one spool file through admission,
an exclusive staging write, the post-copy disk check, publication, and spool
removal. It covers denied admission, an incomplete copy, a failed post-copy
check, a conflict before or during staging, and a failed spool removal. The
model also stops a held sample at either disk check when the search deadline
expires or the user interrupts.
`keepRejectedStep` retains a rejected copy and
`ReduceOutputPublicationWaitsAfterStop` ignores a stop while sampling. Both
violate `Safety`.

The Rust replays run a real child and check the output directory and report
observations. A copy or post-copy failure discards the staged file and keeps
the spool for shutdown cleanup. A failing spool removal preserves the
verified observation. The replay creates a conflicting file during the
post-copy sample and checks that publication preserves its bytes. The model
assumes the writer keeps ownership of its staging name through publication
or discard.

The four held-sample replays use a real process and a disk monitor blocked
before or after the copy. They check that the final name stays absent while a
complete copy awaits verification. The runner returns the stop while the
sample is still held, keeps the spool, and discards its staged file. The check covers the
asynchronous sample wait. `reduce_output_capacity_scan.qnt` also models the
filesystem scans inside the staging worker. The pre-copy scan checks the
existing footprint and the projected write against one reading. The post-copy
scan checks the staged footprint. A stop can return while either scan is held,
and an unconfirmed worker or discard blocks cleanup and final artifact admission.
Late samples cannot authorize publication. The `waitsForScanStep` and
`reclaimsBeforeJoinStep` simulation variants violate these constraints.

`reduce_trial_output_permits.qnt` connects both worker scans through their
one-shot permits. The pre-copy scan requests copy admission. After copying, a
fresh monitor sample must pass before the waiter grants the post-copy scan.
An abandoned wait closes the permit, and a late sample cannot reopen it.
A sample request can race the cutoff. The grant still checks the deadline when
it makes its admission decision.
The model tracks handoff of verified staging and root reclamation after a joined
discard. Reclamation waits for the modeled monitor sample to settle and assumes
other owners have already settled. A refused worker can discard its own file
before joining. A ready receipt requires a separate discard. Broken variants
bypass the live sample or grant the second permit after abandonment.

Lean's `ReduceOutputPublicationModel` proves that publication requires a
complete copy and a successful check, that a destination created before the
commit is preserved, and that a published copy retains its observation if
spool cleanup fails.
`ReduceOutputCapacityScanModel` proves timely acceptance and the join and
discard requirements for reclamation. The held-scan replays check both capacity
scans and verify that the spool and staging work settle before cleanup.
The permit proofs show that both grants require an attached waiter and time
remaining. A native channel replay drops the unanswered pre-copy permit. A
runner replay drops the real staging wait with a post-copy monitor sample held
and checks that the worker discards the staging file before the monitor replies.

```sh
cargo test --locked -p hoimin-cli --lib quint_reduce_output_publication_tracks_only_verified_copies
cargo test --locked -p hoimin-cli --lib reduce_trial_output_samples_obey_run_stop
cargo test --locked -p hoimin-cli --lib quint_reduce_trial_output_stops_while_capacity_scan_is_held
cargo test --locked -p hoimin-cli --lib quint_trial_output_dropped
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceOutputPublicationModel:o')
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceOutputCapacityScanModel:o')
```

## Reduce trial publication after a stop

`reduce_trial_publication.qnt` separates preparation, permission to install an
execution output's final name, and receipt of the result. If the run stops during
preparation, the worker skips installation. The run can also stop while the
filesystem operation is active. A successful publication that settles during
shutdown still contributes its observation. A collision preserves the existing
file and contributes no observation. While publication remains unconfirmed, the
run has no authority to reclaim the root or publish its report.
Dropping the wait closes admission and leaves an already admitted receipt
available to join. `installsAfterDropStep` violates this admission rule.
CI checks all reachable states with TLC. `publishesAfterPreparationStep`
violates the admission rule. `waitsForIoStep`, `forgetsObservationStep`, and
`finalizesWhileHeldStep` violate the stop and receipt rules.

Rust replays hold the worker before or after the native publication check
through the deadline, interrupt, or a dropped wait. After admission they allow
a successful commit or a racing file collision. The recording path accepts a
successful commit once. A staging alias that remains after a hard-link publication blocks
finalization.
`ReduceTrialPublicationModel` proves the admission and receipt conditions with
that cleanup distinction.

```sh
cargo test --locked -p hoimin-cli --lib quint_reduce_joins_trial_publication_before_final_reporting
cargo test --locked -p hoimin-cli --lib quint_reduce_trial_publication_drop_closes_new_admission
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceTrialPublicationModel:o')
```

## Reduce trial spool removal

`reduce_trial_spool_removal.qnt` starts with a published execution output and
its recorded observation. A stop can end the session's wait while the unlink
is active. The worker retains the spool capability until its last possible
operation. Dropping the wait closes admission to a new unlink. A worker that
has already started can finish, and the runner still joins its result.
Completion after a stop does not revise the observation or the primary stop.
Final artifact admission and root cleanup require a joined
worker. The waiter and recovery conditions are also checked in
`ReduceTrialSpoolRemovalModel`. Quint detects the variants that wait for the
unlink past the deadline, drop the observation, or reclaim before joining.
`unlinksAfterDropStep` violates the pre-admission cancellation rule.
CI checks all reachable states with TLC.

The Rust replay blocks the unlink after a real execution commits its output.
It checks the deadline and interrupt paths, the surviving observation, the
report gate while the worker is pending, and successful cleanup after a join.
The dropped-wait replays check the spool before and after native admission
and confirm that root cleanup can reclaim it after joining.

```sh
cargo test --locked -p hoimin-cli --lib quint_reduce_stops_while_releasing_a_published_trial_spool
cargo test --locked -p hoimin-cli --lib quint_reduce_dropped_spool_wait_closes_new_unlinks
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceTrialSpoolRemovalModel:o')
```

## Reduce output copy during shutdown

`reduce_output_copy_stop.qnt` distinguishes a running copy, a returned
result, and completion of the join and discard. The waiter can return a
deadline or interrupt while a copy still owns the source spool and the
temporary file. It uses the established shutdown cutoff to await that
ownership. The model requires a joined copy and a discarded temporary file
before authorizing root cleanup or admitting a report.
`reportWithPendingCopyStep` bypasses that requirement and violates safety.

The Rust replay holds a real copy after staging has begun, then drives the
deadline or interrupt. It checks the final output name, the observation
list, and retention of the spool and root marker state. It also checks
report admission while the copy is held and after an in-grace join. The
worker checks cancellation between bounded reads. A filesystem call
already in progress can outlive the shutdown waiter. A staging discard
failure keeps finalization blocked and supplies a diagnostic. Lean's
`ReduceOutputCopyStopModel` proves the publication and cleanup conditions
and the original cutoff for confirmed discard.

```sh
cargo test --locked -p hoimin-cli --lib quint_reduce_output_copy_obeys_stop_while_held
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceOutputCopyStopModel:o')
```

## Reduce disk check before process launch

`reduce_dispatch_disk.qnt` separates the initial disk check, worker
preparation, and process launch. It exercises unchanged usage, growth
past the owned-byte limit, and equality at the owned-byte and free-space
thresholds. `staleSampleStep` launches using the initial sample after
preparation has exceeded the limit and violates `Safety`.

The Rust replays use a real disk meter and a child that leaves a launch
marker. Periodic sampling is deferred in the fixture to isolate the explicit
checks. An unchanged worker starts the child. Growing one worker file by
8 KiB with 4 KiB of headroom now stops with the owned-byte error before the
child creates its marker. The equality cases are model checks. The new sample
wait is bounded by the existing total deadline.

Lean's `ReduceDispatchDiskModel` reuses the disk guard's threshold rules and
proves that launch requires strict capacity on both readings. It also proves
that missing post-preparation evidence prevents launch. Filesystem changes
after the final sample remain subject to the live monitor.

```sh
cargo test --locked -p hoimin-cli --lib quint_reduce_dispatch_requires_fresh_disk_sample
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceDispatchDiskModel:o')
```

## Reduce dispatch disk-sample stopping rules

`reduce_disk_sample_deadline.qnt` gives the total cutoff priority over a disk
reply or interrupt at the same tick. An earlier interrupt wins over a pending
or ready disk reply. A published disk stop then takes precedence over another
sample. `stallStep` waits after expiry and `ReduceDiskSampleIgnoresPublishedStop`
waits despite a published stop. Both violate `Safety`.

The Rust replay holds the first measurement on the monitor thread and
drives either the total deadline or a first interrupt. Exploration returns
`total_timeout` or `cancelled` while the monitor still owns the sample. An
interrupt fixes the cleanup cutoff before reporting or cleanup begins. The
fixture releases the sample and checks that the runner joins the monitor and
keeps the cutoff. Both dispatch checks use the same stopping rules. The disk
monitor retains responsibility for its outstanding filesystem work.

The published-stop replay obtains a reserve failure from the real monitor and
would hold its next scan. The runner returns the latched failure without
requesting another scan. The other replays check a ready interrupt and expiry
against the same latched reading.

Lean's `ReduceDiskSampleDeadlineModel` proves expiry at and after the cutoff,
priority for an earlier interrupt, and capacity admission before the cutoff.
It also proves that an observed disk stop requires no new sample reply.

```sh
cargo test --locked -p hoimin-cli --lib quint_reduce_held_initial_sample_stops_without_reply
cargo test --locked -p hoimin-cli --lib reduce_observes_a_published_disk_stop_without_waiting_for_another_reading
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceDiskSampleDeadlineModel:o')
```

## Reduce trial preparation ownership

`reduce_trial_preparation.qnt` follows a trial from checkout of its managed
worker through cancellation, process admission, or cleanup. The waiter can
report the deadline or interrupt while restoration or a write still owns the
worker. Dropping the wait closes admission for a queued reset and for the next
edit while the runner retains the task. An already admitted edit can finish.
Cleanup and publication need evidence that the preparation task joined. A
panic releases the managed worker's handles while leaving the join to be
observed. Observing the panic prevents process dispatch and allows finalization
once its other gates pass. An attached wait reports the failure unless an
earlier stop has already won.
`prematureCleanupStep` marks the root before the task joins.
`ReduceTrialPreparationLateAdmission` admits work after the wait was dropped.
The model bounds preparation to two edits and checks all reachable states with
TLC. It treats the process and monitor as settled when checking root cleanup.

The Rust replay pauses an actual capacity check before a worker write. It
checks the stop reason, the absence of child output, and root removal when
preparation finishes within grace. If the task outlives grace, the replay
checks that the root remains unmarked and that report admission refuses the
unsettled disk usage. The worker uses the existing owned reset task and
checks for cancellation between the reset, edits, and mutation.
The abandonment replays hold the blocking queue or the first file edit while
dropping the wait. They observe worker settlement before joining, check that no
next edit ran, and confirm root cleanup can proceed after the join.
The panic replays inject an unwind at the first write's reserve check with the
wait attached or abandoned. The interrupted edit can leave an empty file in
the managed root. The replays check that the next edit and child process never
start, reject report admission after an abandoned worker has panicked but
before its join, and confirm root removal and report delivery after the join.
Lean's `ReduceTrialPreparationModel` checks the stop at exact equality, the
cleanup cutoff, the effect of a dropped wait on admission, and the ownership
requirements for dispatch, cleanup, and publication before and after a panic
is observed.

```sh
cargo test --locked -p hoimin-cli --lib quint_reduce_trial_stop_outlives_held_preparation
cargo test --locked -p hoimin-cli --lib dropped_trial_preparation
cargo test --locked -p hoimin-cli --lib dropped_queued_trial_preparation
cargo test --locked -p hoimin-cli --lib quint_reduce_trial_preparation_panic_requires_join
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceTrialPreparationModel:o')
```

## Reduce input validation and stopping

`reduce_input_stop.qnt` models a read-only worker and a session that accepts its
result. The deadline takes priority at equality, followed by a ready interrupt
and then the worker's result. Only an accepted result can authorize output
directory creation. `waitForReaderStep` defers a stop while the worker is reading
and violates the invariant at the deadline.

The Rust replay holds the saved-plan read boundary and observes the session return
with exit 4 for a deadline or 130 for an interrupt while the worker remains held.
The input driver runs outside Tokio's executor and blocking pool. It can abandon
its wait on cancellation, while an in-flight synchronous read may finish in the
worker. `ReduceInputStopModel` proves stop precedence and the conditions for
accepting input. The model ends at the handoff that authorizes output creation.

```sh
cargo test --locked -p hoimin-cli --lib reduce_input_
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceInputStopModel:o')
```

## Reduce candidate preparation

`reduce_variant_preparation.qnt` follows one candidate from generation through
hashing and handoff to trial execution. The session observes the deadline,
interrupt, and published disk stop in that order before accepting a worker
result. A rejected or late candidate cannot reach trial execution.
`waitsForWorkerStep` delays a stop until the worker replies, and
`acceptsUnhashedStep` accepts an unhashed result. Both violate the invariant.
Dropping the wait prevents queued work from invoking its callback and stops
new work at the next checkpoint.
The worker also checks its deadline before the parked waiter observes it.
`ReduceVariantPreparationLateAdmission` violates safety by starting hashing
after abandonment.

The Rust replays use a controlled callback at the runner's preparation boundary.
They cover a deadline, interrupt, or disk stop while work is held. They also
drop the waiter with queued work, a running callback, or a ready result and let
the callback check the cutoff while its waiter remains parked. The input
implementation calls this check between source operations and hash chunks.
The worker owns immutable inputs and private output bytes. A parser call
already in progress may finish. The model groups the final checkpoint and
ready reply into one transition. The native ready-result replay observes the
reply's disposal separately. `ReduceVariantPreparationModel` proves the
admission, acceptance, and stop precedence rules within the model.

```sh
cargo test --locked -p hoimin-cli --lib quint_variant_preparation
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceVariantPreparationModel:o')
```

## Reduce output directory setup

`reduce_output_directory.qnt` follows output preparation after the input has
been accepted. The session can stop while preparation is held or discard a
ready result after an interrupt. Publication requires an unoccupied final name
and transfers the directory's existing authority. Replacing the public entry
after publication leaves that authority attached to the created directory.
`waitForDirectoryStep` and `reopenOutputStep` violate these properties.
Dropping the wait closes admission for queued preparation. A prepared directory
with an unread result is discarded on its blocking cleanup worker, including
when the Tokio runtime shuts down. The worker can also discard a ready staging
directory at the cutoff while the waiter remains parked.
`ReduceOutputDirectoryInlineCleanup` violates the off-thread discard rule.
CI checks all reachable states with TLC.

The Rust replays hold preparation at the deadline and at a ready interrupt,
insert an occupant before publication, and move the published directory aside
before the session receives it. Linux and macOS open a uniquely named sibling
before an exclusive rename. Windows creates the final directory exclusively
and obtains its handle in the same operation. The model treats publication as
one filesystem operation and assumes control of the staging entry between its
identity check and rename. Preparatory I/O can outlive the caller, and a process
that exits during that interval may leave a staging directory. The replay holds
the blocking queue until abandonment, drops the unread result before shutting
down a current-thread runtime, or observes cleanup before polling the parked
waiter again. A thread-local probe checks where staging removal runs.
`ReduceOutputDirectoryModel` proves stop and collision preservation and shows
that public replacement cannot redirect a write through the retained authority.
It distinguishes cancellation before admission from cleanup owned by a
preparation worker or an unread result after the cutoff.

```sh
cargo test --locked -p hoimin-cli --lib quint_output_directory
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceOutputDirectoryModel:o')
```

## Reduce workspace preparation ownership

`reduce_workspace_preparation.qnt` models one preparation from root creation
through idle disk monitor startup and handoff or rollback. The waiter stops
accepting owners at the total deadline or the first observed interrupt,
whichever comes first. That observation fixes the cleanup cutoff. A worker
that outlives the cutoff retains its root. The model prohibits publishing a
cleanup-ready marker until the preparation owner settles. `prematureReadyStep`
violates that invariant.
Dropping a queued wait prevents preparation from starting. Dropping a wait
with a ready, unread result releases the workspace to a blocking rollback worker,
including when the Tokio runtime shuts down. Abandonment preserves an earlier
cleanup cutoff. A rollback that starts at or after the cutoff marks the root for
recovery. The rollback worker waits for a claim at most until the original deadline.
A ready receipt becomes eligible for rollback at that deadline while the waiter
is still parked. The waiter can observe the timeout after rollback completes.
`ReduceWorkspacePreparationInlineRollback` violates the rollback ownership rule.
CI checks all reachable states of this bounded model with TLC.

The Rust replay holds a real owner after it has copied a shared snapshot or
as it starts the disk monitor. Releasing it during cleanup grace removes the
managed root. Holding it past grace returns `total_timeout` or `cancelled`
with the root still present and unmarked. When the blocking owner later
resumes, it marks the settled root for janitor recovery under the original
cleanup cutoff. A separate replay injects a pending interrupt before input
validation and checks exit 130 and the absence of an output directory. The same signal
monitor is retained when preparation succeeds and execution begins. A
monitor startup error uses the same preparation owner to close the backend
and roll back the root. `lateMonitorHandoffStep` hands off the work from the
monitor startup phase at the deadline and violates the acceptance invariant.
The abandoned-wait replays hold the only blocking thread before dropping a
queued wait and use a task waker to observe a ready result before dropping its
wait. A thread-local probe checks which thread opens the cleanup marker.
The parked-wait replay keeps the ready result alive without polling it until
the worker removes the root, then checks the waiter's deadline result.

Lean's `ReduceWorkspacePreparationModel` proves that the workspace and
monitor must both be ready before the deadline, that marking needs a settled
owner, and that immediate cleanup needs remaining grace.
It also proves that modeled rollback of an abandoned result belongs to the
blocking worker, and that abandonment preserves an earlier cutoff. Its receipt
rules allow an unclaimed owner to retire at the deadline while the waiter is
parked, preserve a timely handoff, and reject a claim at the deadline. An earlier
interrupt shortens the cutoff. An interrupt observed at or after the deadline keeps the
original cutoff. The root-removal replay assumes successful cleanup I/O. A blocked
filesystem operation can continue in its owner after the waiter stops. If the
CLI process exits first, the unmarked root remains subject to the usual
janitor age and lease checks.

```sh
cargo test --locked -p hoimin-cli --lib quint_reduce_preparation_ends_without_transferring_late_workspace
cargo test --locked -p hoimin-cli --lib disk_monitor_start_failure_releases_the_prepared_root
cargo test --locked -p hoimin-cli --lib quint_reduce_interrupt_before_input_keeps_output_absent
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceWorkspacePreparationModel:o')
```

## Workspace snapshot length during restoration

`workspace_snapshot_length.qnt` follows the manifest length, the length of
the opened snapshot, and the bytes available when restoration reads it. An
opening length mismatch stops before changing that file in the worker. A
mid-read mismatch stops with at most the manifest length written. A rewind
after comparing the worker to its snapshot starts a new read with the same
manifest bound. `unboundedReadStep` admits appended bytes and violates that
bound. The model tracks byte counts and treats snapshot content as immutable
apart from the modeled length changes.

Rust replays exact, grown, and shortened files through the real reset path.
The late changes occur just before the production rewind operation. The
same descriptor check and byte bound apply when creating a worker from its
shared snapshot. Lean's `WorkspaceSnapshotLengthModel` proves the write
bound and the length conditions for reporting a successful restoration.

`workspace_compare_length.qnt` covers the other side of the comparison. Once
the opened worker file matches the manifest length, the comparison accepts
that length from both streams, with an extra read of one byte to detect
growth. A size change during comparison stops restoration for that file.
The Rust replays change the worker file after the descriptor length check.
`unboundedTargetStep` exposes the old comparison that reads beyond the
manifest length. Lean proves that a comparison can return an equality
verdict only at the exact length.

```sh
cargo test --locked -p hoimin-cli --lib quint_reset_checks_snapshot_length_and_bounds_restoration
cargo test --locked -p hoimin-cli --lib quint_reset_requires_exact_worker_length_during_comparison
(cd formal/HoiminOracle && lake build '+HoiminOracle.WorkspaceSnapshotLengthModel:o')
```

## Reduce initial preparation capacity

`reduce_preparation_capacity.qnt` distinguishes the source inventory from
bytes already present in the run root and artifact directory. Snapshot
admission adds the planned snapshot and worker copies to that observation.
The snapshot writer checks the same projection as source bytes arrive.
Before worker creation, a fresh owned-root sample includes the completed
snapshot and any changes to the output directory. Its projection adds only
the pending worker copy. `logicalOnlyStep` admits a snapshot at the limit
by omitting existing metadata from the projection.

Rust replays exact-limit and source-growth cases against the snapshot writer.
Runner tests cover management files already present before copying, output
already present at startup, and output that grows between copies. The first
two cases stop before the snapshot completes. The last stops after the
snapshot and before worker creation. Lean's `ReducePreparationCapacityModel`
proves the snapshot prefix bound and the need for a fresh worker observation.
The admission gates account for management files after root creation and
before any snapshot payload is copied.

```sh
cargo test --locked -p hoimin-cli --lib preparation_admits_copies_against_all_owned_bytes
cargo test --locked -p hoimin-cli --lib quint_reduce_snapshot_growth_rechecks_the_owned_projection
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReducePreparationCapacityModel:o')
```

## Reduce worker owned-byte budget

`reduce_owned_write_budget.qnt` starts with the owned-byte count returned by
the disk monitor immediately before trial preparation. A write charges its
whole payload against that running upper bound. When the projection reaches
the limit, the worker checks the owned roots again after truncation or
removal. A successful recheck credits the measured reduction and sets the
new bound. A failed remeasurement or a projected total at or above the
limit prevents the payload write. `unguardedStep` writes past the limit and
violates the invariant.

The model assumes that trial preparation supplies the only writes to those
roots between samples. The dispatch gate measures all roots again before
launch. Windows charges every live hard link because its meter counts file
entries individually. Unix charges each file once. Lean's
`ReduceOwnedWriteBudgetModel` proves the upper bound after a successful
write, including a partial write, and the rejection at exact equality.

Rust replays the six numeric histories and checks the count of scans. A
runner regression verifies that an oversized payload leaves the truncated
worker file empty. Its control replaces a larger old file and succeeds
after a remeasurement confirms the reclaimed space.

```sh
cargo test --locked -p hoimin-cli --lib quint_reduce_owned_write_budget_reuses_or_refreshes_the_bound
cargo test --locked -p hoimin-cli --lib trial_remeasures_owned_bytes_after_reclaim_before_writing
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceOwnedWriteBudgetModel:o')
```

## Reduce worker write reserve

`reduce_worker_write_reserve.qnt` models reopening a destination for
replacement, sampling its free space, and admitting the payload. The
sample follows truncation or removal of the old file, so it includes space
the filesystem has actually released. The payload must leave strictly
more free space than the saved reserve. `unguardedWriteStep` writes at the
exact threshold and violates the write invariant.

Rust takes the sample from the opened output file for restoration, variant
edits, and mutation writes. A refused write leaves the disposable worker
without the new payload. Failed restoration discards the worker through
its existing cleanup path. Capacity refusal returns exit 4, and a failed
sample returns exit 3. The replay observes the empty destination at the
sampling boundary, covers a real accepted write, and checks that a stopped
trial never launches a child. Lean's `ReduceWorkerWriteReserveModel` proves
the sampled write bound and the independent dispatch gate. The final
dispatch sample covers aggregate owned bytes as well as free space.
Filesystem activity between samples can change the available space.

```sh
cargo test --locked -p hoimin-cli --lib quint_reduce_worker_write_reserve_guards_each_operation
cargo test --locked -p hoimin-cli --lib quint_reduce_dispatch_requires_fresh_disk_sample
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceWorkerWriteReserveModel:o')
```

## Shell workspace copy capacity

The shell capacity, projected-stop, and cleanup-authorization models run TLC
over their finite domains in CI. Their negative controls use fixed Quint
simulation traces.

`shell_workspace_copy_capacity.qnt` covers preflight and two concurrent worker
copies. Preflight counts both managed roots and projects the snapshot and every
planned worker. Each worker then samples current usage and reserves its full
copy before creating its directory. The second worker includes the first
worker's reservation even when the first worker has yet to write a byte.
`ignoresPendingStep` exceeds the limit after an increase in delivery usage.

Rust replays the five scenarios using real roots and pauses the first copy
before it writes. The shared write budget also tracks reservations by
destination filesystem. Lean checks the owned limit across snapshot prefixes,
outstanding worker reservations, and settlement after a copy returns.

```sh
cargo test --locked -p hoimin-cli --lib quint_shell_workspace_copies_charge_live_and_pending_bytes
(cd formal/HoiminOracle && lake build '+HoiminOracle.ShellWorkspaceCopyCapacityModel:o')
```

## Candidate spool capacity

`candidate_spool_capacity.qnt` checks capacity before each JSONL append. The
record's full extent includes its newline. An owned limit, filesystem reserve,
or invalid sequence leaves the accepted prefix and sequence unchanged. The
`writeBeforeAdmissionStep` control writes a denied record and violates both the
extent and owned-limit invariants.

Rust replays the recorded prefixes against real spool files. The filesystem
case uses a reserve that rejects on the host without consuming disk space.
An end-to-end run checks that a capacity failure discards the unfinished spool
and stops before publishing candidates. Lean proves the strict inequalities
for a complete record and preservation of state on admission failure.

```sh
cargo test --locked -p hoimin-cli --lib quint_candidate_spool_admits_complete_records_before_writing
cargo test --locked -p hoimin-cli --test run_e2e candidate_spool_stops_at_owned_capacity_before_publishing_candidates
(cd formal/HoiminOracle && lake build '+HoiminOracle.CandidateSpoolCapacityModel:o')
```

## Shell worker payload capacity

`shell_worker_write_capacity.qnt` follows two workers replacing files. Each
worker measures after opening the destination for a rewrite. The next writer
accounts for the first writer's pending charge while its file is still empty.
`ignoresOutstandingStep` permits a second write that crosses the shared limit.
Rust replays the cases with real file descriptors, including a failed write
that leaves a partial file. Lean checks both capacity limits with pending
writes and proves that settling a partial write cannot increase reserved usage.

```sh
cargo test --locked -p hoimin-cli --lib quint_worker_payloads_hold_capacity_until_the_synchronous_write_returns
(cd formal/HoiminOracle && lake build '+HoiminOracle.ShellWorkerWriteCapacityModel:o')
```

## Projected disk stops in reports

`projected_disk_stop.qnt` preserves a prewrite capacity refusal in the final
disk report. The report includes the diagnostic message and leaves the fields
for measured bytes empty. Later effect failures preserve the first evidence,
including when their code matches the first observation. Repeated evidence
appears once. `losesRefusalStep` omits a refusal and violates the invariant.

Rust replays the first effect through the run state machine and drains its
outputs through `RunFinished`. The end-to-end candidate spool case parses the
actual JSONL summary. Lean also proves that a later effect failure preserves
the primary reason and that replaying the same failure is idempotent.

```sh
cargo test --locked -p hoimin-core --lib quint_disk_stop_report_retains_projected_failures_without_synthetic_samples
(cd formal/HoiminOracle && lake build '+HoiminOracle.ProjectedDiskStopModel:o')
```

## Disk stops during cleanup

`cleanup_disk_stop.qnt` covers a disk threshold reached after the cleanup request
was issued and before its completion. The same cleanup request returns its
reservations, then the final report contains the stop and an unsuccessful
exit. A failed sample preserves the completed result. A prior reason keeps
precedence. A report that has already been issued
keeps its original evidence and effect identity. `discardsCleanupSampleStep`
reports success despite the stop.

Rust replays the cleanup and report completions against the run state machine.
The general stop and worker models also replay a measured stop while cleanup
is pending. The cleanup request retains its identity and the report includes
the measured stop even when a deadline had already stopped normal execution.
The shell regression supplies a failing disk sample at the pre-cleanup
checkpoint and parses the actual JSONL report. Lean proves that the sample
preserves cleanup ownership and that the original request completes once.

```sh
cargo test --locked -p hoimin-core -p hoimin-cli --lib cleanup_disk_stop
(cd formal/HoiminOracle && lake build '+HoiminOracle.CleanupDiskStopModel:o')
```

## Final disk sample after draining

`final_disk_sample.qnt` places the final policy sample after process and output
drain and after the execution-root measurement. A threshold reached during
that measurement enters the final report. The monitor must join before
cleanup, and handling the stop does not repeat the drain or the capacity
sample. The `missesLateReserveStep` control samples before capacity changes.

The shell replays the healthy and late-reserve histories with a controlled
meter and a pause in the execution-root measurement. Lean checks the cleanup
admission evidence, preservation of the first stop, and the shutdown cutoff.

```sh
cargo test --locked -p hoimin-cli --lib final_disk_sample_observes_capacity_after_the_execution_scan
(cd formal/HoiminOracle && lake build '+HoiminOracle.FinalDiskSampleModel:o')
```

## Capacity evidence after a failed cleanup sample

`cleanup_measurement_evidence.qnt` covers a final sample that confirms a
capacity violation after an earlier sample failed. Cleanup uses the first
confirmed violation and retains the earlier error as secondary evidence.
A stop already recorded for the run keeps precedence. The
`losesMeasurementStep` control allows an earlier error to hide a later
measured violation.

The core replays the measurement batches through cleanup and reads the final
run summary. The shell reproduces the failed sample and later reserve reading
with the execution scan paused. Lean checks primary selection and retention
of secondary evidence.

```sh
cargo test --locked -p hoimin-core --lib quint_cleanup_observation_retains_primary_and_secondary_evidence
cargo test --locked -p hoimin-cli --lib a_failed_cleanup_sample_does_not_hide_a_later_measured_stop
(cd formal/HoiminOracle && lake build '+HoiminOracle.CleanupMeasurementEvidenceModel:o')
```

## Cleanup thread admission

`cleanup_thread_admission.qnt` checks the same cutoff before spawning a
cleanup thread and again when the job starts. A queued job whose waiter has
cancelled also skips the operation. `startsAfterCutoffStep` runs a job at
the deadline. Rust replays both expiry points and cancellation using the
paused Tokio clock. Lean proves the spawn and execution guards.

The shell passes the original cutoff to managed-root removal. Recursive
removal and namespace claims keep that cutoff when applying their local
slicing budgets.

```sh
cargo test --locked -p hoimin-cli --lib cleanup_thread_obeys_the_admission_window
(cd formal/HoiminOracle && lake build '+HoiminOracle.CleanupThreadAdmissionModel:o')
```

## Process backend close cutoff

`process_close_cutoff.qnt` starts after the process and output tasks settle.
Backend close checks the original cutoff before submission and again in the
blocking worker. Cancelling a queued job prevents backend entry. Its
closure may retain the permit until the blocking queue discards it.
[`environment_backend`](../../docs/development/work/database-isolation/README.md#when-a-queued-close-retains-the-permit)
tracks the resulting delay across shutdown owners. The previous ordering
permits late backend work in `ProcessCloseWithoutCutoff`.

Reap and output-drain evidence remain available when close is skipped or
times out. The Rust replay checks whether the backend actually ran using a
one-shot fault. Lean proves the admission conditions and evidence preservation.
A close that already entered a blocking system call can finish after cutoff.
`process_close_retry.qnt` follows that case through a concurrent retry and the
next funded attempt. The blocking worker retains exclusive admission across
its caller's timeout. Waiting retries use their own cutoffs and consume no
blocking thread. `ProcessCloseForgetsRunningAttempt` admits overlapping work.

```sh
cargo test --locked -p hoimin-cli --lib shutdown_budget_refuses_late_backend_close
cargo test --locked -p hoimin-cli --lib shutdown_retry_waits_for_the_running_backend_close
(cd formal/HoiminOracle && lake build '+HoiminOracle.ProcessCloseCutoffModel:o')
```

## Owned process drain before spawn

`process_owned_drain.qnt` follows a request from submission through setup,
execution, output drain and settlement. It also represents cancellation or
failure during setup. The waiter can detach in every owned phase.
`ProcessDrainForgetsSetup` treats queued and preparing work as settled and
violates `Safety`.

Rust first polls the real handler, then drops the waiter while the task is
queued or paused inside setup. Neither observation reports quiescence until
the owned task exits. Lean proves that detaching preserves drain evidence
and that an active request prevents a ready drain. These checks assume the
caller has stopped submitting new requests before cleanup.

```sh
cargo test --locked -p hoimin-cli --lib process_drain_accounts_for_owned_requests_before_spawn
(cd formal/HoiminOracle && lake build '+HoiminOracle.ProcessOwnedDrainModel:o')
```

## Process-tree quiescence probe cutoff

`process_probe_cutoff.qnt` checks the same deadline at submission, worker
entry, and result observation. An expired wait leaves tree absence unproven.
The worker retains the supervisor through destruction even after the waiter
returns. `ProcessProbeIgnoresQueueExpiry` starts a queued probe after the
cutoff. `forgetRunningOwnerStep` permits backend close while a timed-out
probe still holds the supervisor.

The Rust replays hold the blocking pool to verify the wait ends before a
worker becomes available, and pause an admitted probe and its resource
destruction separately to verify the shutdown drain. Lean proves that expiry
alone cannot release ownership and that observing absence requires a timely
result.

```sh
cargo test --locked -p hoimin-cli --lib quiescence_probe_does_not_start_after_its_queue_expires
cargo test --locked -p hoimin-cli --lib expired_running_probe_blocks_shutdown_through_resource_destruction
(cd formal/HoiminOracle && lake build '+HoiminOracle.ProcessProbeCutoffModel:o')
```

## Process output admission refusals

`process_output_admission.qnt` models the output collector recording a
workspace limit or filesystem reserve refusal before it requests root
cancellation. The recorded refusal remains primary even when a pipe
fails or the collector misses its join deadline. A distinct drain
failure and a process failure follow it in that order. Repeating the
same refusal in the collector result adds no second diagnostic. The
join deadline still controls output-quiescence evidence. Lean proves
the diagnostic rules. Rust replays the traces and drives a real write
budget while a sender keeps the output stream open past the cutoff.

```sh
cargo test --locked -p hoimin-cli --lib process_output_admission_matches_quint
cargo test --locked -p hoimin-cli --lib output_join_preserves_disk_refusal_before_eof
(cd formal/HoiminOracle && lake build '+HoiminOracle.ProcessOutputProofs:o')
```

`process_spool_failure.qnt` models a collector that has observed an
open or write failure while it is still draining output. The collector
records its first such failure before continuing to EOF. If the join
deadline expires, an already observed failure remains fatal and the
timeout follows it. A distinct pipe or join failure retains its usual
priority, with the spool failure attached as a diagnostic. The same
observed and returned errors are reported once. The recorded failure
does not establish that the collector joined. Lean proves the merge
rules, and Rust checks both real file errors and model traces.

```sh
cargo test --locked -p hoimin-cli --lib observed_spool_failure_matches_quint
cargo test --locked -p hoimin-cli --lib output_join_keeps_known_create_failure_when_eof_stalls
cargo test --locked -p hoimin-cli --lib deferred_file_write_error_still_drains_to_eof
(cd formal/HoiminOracle && lake build '+HoiminOracle.ProcessOutputProofs:o')
```

## Published spool failures and cleanup

[The first-write table](../HoiminOracle/corpus/process-spool-failure.jsonl)
combines three capacity and write outcomes, three results for each
pipe, three collector schedules and two process results. All 162
histories start with an empty spool. A two-byte write hits the owned
limit, violates the free-space reserve or reaches a read-only file.
The collector can return its error at EOF, be cancelled before the
join, or miss its deadline with a sender still open.

Rust uses the actual write budget, file sink and collector. The replay
checks both pending charges before and after draining. It forces a
fresh owned-byte scan and a separate refusal on the destination
filesystem. Neither probe adds a charge. The two capacity refusals
leave zero pending bytes. An admitted write that fails before
acknowledgement leaves both charges in place, even if the collector
joins. The fixture assumes more than three free bytes on the host.
Lean proves the charge rule for unconfirmed writes and the preservation
of prior charges across any sequence of such failures and refusals.

A cancellation waiter reads the first published failure at wake time.
Reversing publication and cancellation would leave the same final
error but the waiter would miss it. A control test exercises that
ordering. The replay checks the merged diagnostics and then the
result after process termination. A refusal remains primary. A
process failure can hide an ordinary write error.

In 102 histories the final diagnostic sequence is compatible with
both collector outcomes. Lean proves exactly when this happens and
constructs witnesses for any finite list of modeled observations.
The [pair table](../HoiminOracle/corpus/process-spool-pairs.jsonl)
groups stdout and stderr errors as pipe failures after the individual
checks. Its 21 rows and columns use the same order. Rust replays 729
ordered pairs of representative outcomes through the handler's
completion guards, shutdown report and execution cleanup gate.
With reap, scan and monitor completion confirmed, 100 diagnostic pairs
always permit cleanup, 185 always defer it and 156 allow either
decision. For each null entry the test requires both outcomes.
The table describes cleanup admission for already published failures.
It does not model successful writes, host scheduling probabilities
or the result of deleting a workspace.

```sh
(cd formal/HoiminOracle && lake exe generate_process_output -- --check-spool corpus/process-spool-failure.jsonl)
(cd formal/HoiminOracle && lake exe generate_process_output -- --check-spool-pairs corpus/process-spool-pairs.jsonl)
cargo test --locked -p hoimin-cli --lib spool_oracle::
```

## Process output and shutdown evidence

[The drain table](../HoiminOracle/corpus/process-output-drain.jsonl)
covers 27 combinations of stdout, stderr and collector results. Each
task has already returned success or an I/O error, or stays pending
through the shared deadline. No previous spool error is recorded.

Lean proves that aborting stderr after a definite stdout failure and
folding the remaining results in reverse order selects the first
definite failure, then the first timeout if no failure occurred.
Success and a collector write error each establish that the collector
joined. A pipe error or the shared timeout code leaves this question
open. Across any list of completed drains, a later success cannot
restore missing evidence.

Rust runs the table through the selector and through Tokio tasks with
a paused clock. It checks the selected error code, the mutant result
after exit zero, and the handler's shutdown report after another
successful completion. Four rows allow the run to continue with
incomplete output even though the collector missed its deadline.
Fourteen rows stop the run on an I/O error after the collector joined.

The [final disk sample](#final-disk-sample-after-draining) model takes
the accumulated collector evidence. Lean checks that all 16 combinations
of reap, collector, measurement and monitor observations agree with
the disk lifecycle and the extra measurement check in the shell.
Once a collector misses its deadline, every accepted continuation of
that lifecycle preserves the output failure. Neither a successful
removal nor a failed removal attempt can be recorded for either root.
The lifecycle can still record a deferral or retention.

The Rust test passes the handler report to execution finalization
with controlled measurement and monitor outcomes. Across the 216
combinations, cleanup is admitted once in 18 and refused in 198.
The test also checks that a second request cannot repeat admission and
that fresh positive observations cannot undo an earlier failure.
These checks cover permission to start removal. They do not exercise
filesystem deletion or bound operating system scheduling delays.

```sh
(cd formal/HoiminOracle && lake exe generate_process_output -- --check-drain corpus/process-output-drain.jsonl)
cargo test --locked -p hoimin-cli --lib output_drain_failure_selection_matches_lean
cargo test --locked -p hoimin-cli --lib output_join_evidence_matches_lean
```

## Process recovery after a failed termination signal

`process_termination_recovery.qnt` follows a failed process-tree signal through
root recovery, tree observation, and supervisor destruction. The effect retains
the original signal error. Shutdown can confirm reaping after it obtains all
three observations. `ProcessTerminationDiscardsRecoveryProof` loses that proof.

The Rust replay injects two termination errors for a real child and checks the
error and shutdown report after recovery. Scripted replays cover a reaped root
with missing or failed tree evidence. Lean proves that shutdown confirmation
requires the root reap, tree absence, and successful supervisor destruction.

```sh
cargo test --locked -p hoimin-cli --lib failed_group_signals_keep_the_error_but_allow_verified_reap
cargo test --locked -p hoimin-cli --lib reaped_root_cannot_prove_tree_absence_after_failed_group_signals
(cd formal/HoiminOracle && lake build '+HoiminOracle.ProcessTerminationRecoveryModel:o')
```

`process_root_wait.qnt` checks the bounded waits within root recovery. The
first expiry admits one root signal and a second wait. A successful second
wait establishes reaping even after a signal error. The error remains primary
and a later probe error is appended. `ProcessRootWaitLosesReap` drops the
second wait's evidence after a failed signal.

```sh
cargo test --locked -p hoimin-cli --lib bounded_root_reaping_preserves_kill_and_wait_errors_in_order
cargo test --locked -p hoimin-cli --lib a_failed_root_kill_does_not_skip_probe_after_successful_wait
(cd formal/HoiminOracle && lake build '+HoiminOracle.ProcessRootWaitModel:o')
```

`process_unattached_reap.qnt` models the bounded root wait after attachment
fails. A signal error leaves the wait available. Attachment remains the
primary diagnostic and cleanup errors follow in operation order. The wait
supplies root reap evidence for the lifecycle.
`ProcessUnattachedSkipsWait` gives up the wait after a signal error.

An internal Rust fixture replays the signal and wait outcomes with paused
time, including timeouts and simultaneous diagnostics. The native Unix
attachment fixtures also exercise the process handler's drain report.

```sh
cargo test --locked -p hoimin-cli --lib unattached_root_cleanup_keeps_termination_errors_and_bounds_reaping
cargo test --locked -p hoimin-cli --lib failed_attachment_reaps_the_root
(cd formal/HoiminOracle && lake build '+HoiminOracle.ProcessUnattachedReapModel:o')
```

`process_attachment_cleanup.qnt` composes root evidence with backend cleanup
and supervisor destruction. `ProcessAttachmentTrustsDisposal` accepts a
successful destruction after backend cleanup failed or stayed unproven.
The portable Unix fixtures replay the failure with a real root. Scripted
outcomes cover a backend that still has work and a failed destruction.

```sh
cargo test --locked -p hoimin-cli --lib failed_attachment_reaps_the_root
cargo test --locked -p hoimin-cli --lib attachment_failure_requires_confirmed_supervisor_cleanup
(cd formal/HoiminOracle && lake build '+HoiminOracle.ProcessAttachmentCleanupModel:o')
```

`process_reaped_retry.qnt` starts after natural root exit and a failed
supervisor operation. It retains the first diagnostic and accepts evidence
from a successful retry or a subsequent probe. `ProcessReapedRetryLosesEvidence`
discards the retry's proof. The portable Unix Rust fixture exercises both
confirmation paths with a real reaped child and injected probe failures.

```sh
cargo test --locked -p hoimin-cli --lib natural_exit_keeps_reap_evidence_after_a_cleanup_error
(cd formal/HoiminOracle && lake build '+HoiminOracle.ProcessReapedRetryModel:o')
```

`windows_job_notifications.qnt` models reading the nested Job Object's
completion port after the root exit barrier. An empty queue completes
classification using the notifications observed so far. An observed
memory-limit notification takes precedence over a process-limit
notification. A read error ends classification with its diagnostic,
including after either kind of notification. The legacy variant treats a
read error as an empty queue. Lean proves the classification rule for
arbitrary notification sequences. The Rust replay injects read outcomes,
and a Windows fixture posts a malformed notification to a real completion
port. The model assumes only the notifications Windows actually delivers.
[Job Object notification delivery](https://learn.microsoft.com/en-us/windows/win32/procthread/job-objects)

```sh
cargo test --locked -p hoimin-cli --lib job_notification_classification_matches_quint
(cd formal/HoiminOracle && lake build '+HoiminOracle.WindowsJobNotificationsModel:o')
```

On 64-bit Windows, run the completion-port fixture with
`cargo test --locked -p hoimin-cli --lib malformed_nested_notification_is_a_classification_error`.

`windows_job_accounting.qnt` models the active-process count shared by
the run registry and nested-job cleanup. The reported length must cover
the entire `ActiveProcesses` field and fit within the supplied buffer
before Rust reads the count. Only a valid zero can clear retained roots
on a zero-process notification or confirm that a nested job is
quiescent. Lean proves the validity and empty-result conditions, and
Rust replays successful, short, oversized, and failed queries.
[QueryInformationJobObject documentation](https://learn.microsoft.com/en-us/windows/win32/api/jobapi2/nf-jobapi2-queryinformationjobobject)

```sh
cargo test --locked -p hoimin-cli --lib job_accounting_matches_quint
(cd formal/HoiminOracle && lake build '+HoiminOracle.WindowsJobNotificationsModel:o')
```

`windows_run_close.qnt` models the Windows run-wide job's admission
checks and termination request under one mutex. The run stops admitting
processes before sending the first termination request. A failed request
leaves the run closed and retryable. Successful requests are remembered,
and an earlier preparation cannot bypass the attachment check. Lean
proves the transition and retry conditions, and Rust replays them using
the production close state. The close outcome records whether Windows
accepted the termination request. [TerminateJobObject documentation](https://learn.microsoft.com/en-us/windows/win32/api/jobapi2/nf-jobapi2-terminatejobobject)

```sh
cargo test --locked -p hoimin-cli --lib windows_run_close_matches_quint
(cd formal/HoiminOracle && lake build '+HoiminOracle.WindowsJobNotificationsModel:o')
```

`windows_root_job_termination.qnt` models termination and accounting for
an individual Windows job in either resource backend. A failed termination
request returns its error without reading the active-process count and permits a later
request. Once a request is accepted, subsequent calls read the count
again without resending the request, even if the previous read failed.
The refresh after root reap also reads the count without sending a
request. Only a fresh, valid zero confirms quiescence. Lean proves these
conditions for arbitrary counts and composes them with accounting reply
validation. Rust replays the directed and fixed-seed traces with injected
replies, and a Windows fixture supplies accounting replies through the
portable supervisor. The model takes decoded counts from the accounting
model and treats timing and final handle closure as outside this transition.

```sh
cargo test --locked -p hoimin-cli --lib windows_root_job_termination_matches_quint
(cd formal/HoiminOracle && lake build '+HoiminOracle.WindowsJobNotificationsModel:o')
```

On Windows, run the portable supervisor fixture with
`cargo test --locked -p hoimin-cli --lib portable_job_requires_fresh_accounting_after_termination_request`.

`windows_job_notification_drain.qnt` bounds each completion-port drain to
4,096 nonblocking reads, including the read that observes an empty queue.
When a run-wide drain reaches the limit during exit observation, it leaves
unread notifications in the queue for a later pass. Preparing or attaching
a new process still requires observing an empty run-wide queue. Nested-job
classification also requires an empty queue and returns a timeout when its
read budget runs out. A read error remains visible even on the last
admitted read. Lean proves the bound for arbitrary packet sequences and that
an occupied queue leaves exactly the unread suffix. Rust replays the
bounded prefixes, and Windows fixtures exercise the real completion ports.

```sh
cargo test --locked -p hoimin-cli --lib follows_notification_budget
(cd formal/HoiminOracle && lake build '+HoiminOracle.WindowsJobNotificationsModel:o')
```

`windows_root_exit_registry.qnt` models how the run-wide Job Object
applies completion packets. An exit packet selects the oldest registration
for its PID. The selected registration remains pending until its own
process handle signals. A failed nonblocking wait preserves the
registration and its diagnostic. Subsequent exit observations recheck that
pending registration by UUID. A zero-process packet clears the registry
when a valid accounting query confirms zero. The legacy variant removes a
live registration on a matching PID alone. Lean proves the first-match and
handle-confirmation rules for arbitrary lists. Rust replays the model with
injected wait replies. A Windows fixture posts a matching packet while a
real process is live. Packet delivery and OS timing are outside the model.
[Windows Job Object notifications](https://learn.microsoft.com/en-us/windows/win32/api/winnt/ns-winnt-jobobject_associate_completion_port)

```sh
cargo test --locked -p hoimin-cli --lib windows_root_exit_registry_matches_quint
(cd formal/HoiminOracle && lake build '+HoiminOracle.WindowsJobNotificationsModel:o')
```

`windows_root_registry_sweep.qnt` models the bounded registration check
before each successful admission to a Windows run job. Job Object exit
notifications can be lost. The admission check probes at most 16 owned
handles and releases a registration when its handle signals. An
unsignaled handle or a failed check stays registered. Each round has a
fixed end, so appending roots does not postpone the next round.
Notification-driven removals adjust the round's indices. Lean proves the
probe bound, progress through a pending round, and preservation of the
indices after removals. Rust replays both ordinary and adversarial
schedules with injected handle replies. A Windows fixture exercises
admission with a real exited process whose notification never reaches the
run port.
[Job Object notification delivery](https://learn.microsoft.com/en-us/windows/win32/procthread/job-objects#job-limits-and-notifications)

```sh
cargo test --locked -p hoimin-cli --lib windows_root_registry_sweep_matches_quint
(cd formal/HoiminOracle && lake build '+HoiminOracle.WindowsJobNotificationsModel:o')
```

`windows_root_exit_barrier.qnt` follows the run-wide registration before
and after waiting on the owned process handle. An already consumed exit
notification completes the barrier immediately. If the first drain
fails, a single zero-time check of the owned handle can confirm the exit.
An unsuccessful check preserves the original drain error. After an
attempted wait, the registry is checked again, including when the wait
fails. If neither the registry nor the handle confirms the exit, the
wait error takes precedence over a later drain error. A handle check in
the barrier leaves the registration to the registry's normal retirement
rules. Lean proves these decisions. Rust replays the observation
combinations, and Windows fixtures exercise failures in both drains.
[WaitForSingleObject documentation](https://learn.microsoft.com/en-us/windows/win32/api/synchapi/nf-synchapi-waitforsingleobject)

```sh
cargo test --locked -p hoimin-cli --lib root_exit_barrier_matches_quint
(cd formal/HoiminOracle && lake build '+HoiminOracle.WindowsJobNotificationsModel:o')
```

`windows_root_startup.qnt` follows assignment of a suspended root to
the run and nested Job Objects, registration of its exit handle, and
one call to resume the primary thread. The launcher calls
`ResumeThread` only after both assignments and registration succeed.
Once run assignment succeeds, the registry retains a process handle
on every later failure.
If nested assignment and exit-handle registration both fail, the
nested assignment error is returned. Startup succeeds only when
`ResumeThread` reports a previous suspend count of one. Lean proves
these conditions, and Rust replays the action order and error outcomes.
[Windows ResumeThread contract](https://learn.microsoft.com/en-us/windows/win32/api/processthreadsapi/nf-processthreadsapi-resumethread)

```sh
cargo test --locked -p hoimin-cli --lib windows_root_startup_matches_quint
(cd formal/HoiminOracle && lake build '+HoiminOracle.WindowsRootStartupModel:o')
```

`windows_thread_owner.qnt` follows the thread ID selected from the system
snapshot. The launcher reads the owner PID from the opened thread handle,
then uses that same handle to resume the thread only if the PID matches
the retained process. A foreign or unreadable owner ends the attempt.
Lean proves the admission rule for arbitrary process IDs. Rust replays
the decisions and checks the owner of a live thread in a Windows fixture.
[Windows thread owner query](https://learn.microsoft.com/en-us/windows/win32/api/processthreadsapi/nf-processthreadsapi-getprocessidofthread)

```sh
cargo test --locked -p hoimin-cli --lib windows_thread_owner_matches_quint
(cd formal/HoiminOracle && lake build '+HoiminOracle.WindowsRootStartupModel:o')
```

`windows_thread_snapshot.qnt` models selecting an entry from the thread
snapshot. Selection requires a clean end to the enumeration and exactly
one complete entry with the target PID. The returned byte count must
include both the thread ID and its owner PID. A second match makes the
selection ambiguous. A short entry or a read error fails the search even
after a candidate is found. Windows `ERROR_NO_MORE_FILES` marks the end
of the snapshot. Lean proves the selection and termination conditions.
Rust tests replay the cases, and a Windows fixture checks a snapshot
without thread entries. [Thread32First documentation](https://learn.microsoft.com/en-us/windows/win32/api/tlhelp32/nf-tlhelp32-thread32first)
[Thread32Next documentation](https://learn.microsoft.com/en-us/windows/win32/api/tlhelp32/nf-tlhelp32-thread32next)

```sh
cargo test --locked -p hoimin-cli --lib windows_thread_snapshot_matches_quint
(cd formal/HoiminOracle && lake build '+HoiminOracle.WindowsRootStartupModel:o')
```

`process_wait_authority.qnt` distinguishes an observed reap from an `ECHILD`
wait error. `ECHILD` revokes authority to retry root operations or signal the
numeric process group. A root dropped with no terminal wait observation
requires a non-reaping child check before sending a signal.
`ProcessWaitRetriesLostRoot` continues root recovery after `ECHILD`.

The scripted Rust fixture checks retry attempts. Unix fixtures exercise a
child reaped by a separate wait and a live child terminated when its owner is
dropped. The model treats a later ownership check as an observation and does
not model an independent reaper racing the kernel operation itself.

```sh
cargo test --locked -p hoimin-cli --lib external_reap_error_never_retries_root_operations
cargo test --locked -p hoimin-cli --lib process::root::tests
(cd formal/HoiminOracle && lake build '+HoiminOracle.ProcessWaitAuthorityModel:o')
```

`process_group_fallback.qnt` models destruction of a portable Unix process
group. Only the root owner can issue fallback signals, and it first checks
child ownership without reaping. Cancellation also checks ownership before
requesting a numeric group signal. `ProcessGroupFallbackSignalsFromSupervisor`
signals directly from supervisor destruction. The Lean process-group corpus
checks supervisor destruction at every reachable state, and the Rust fixture
releases the supervisor and root of a real group in that order.

```sh
cargo test --locked -p hoimin-cli --lib root_owner_terminates_the_portable_group
cargo test --locked -p hoimin-cli --lib unix_process_group_histories_match_lean_oracle
(cd formal/HoiminOracle && lake exe generate_process_group --check corpus/process-group.jsonl)
```

`process_group_dispatch.qnt` follows numeric group termination through the
blocking queue. A worker needs a fresh child check and a live root owner at
execution. Loss reported by the child check revokes shared authority, and
owner destruction revokes it before releasing the child handle.
`ProcessGroupDispatchTrustsQueue` sends using the earlier queue observation.

An internal Rust fixture holds the only blocking worker and reaps a real
child while termination waits in the queue. Its portable signal adapter
records attempted group signals without sending them. A separate fixture
checks revocation while the operating system still recognizes the child.
The check and signal are serialized with owner release inside hoimin. The
model treats them as one transition and excludes an external reaper racing
that transition itself.

```sh
cargo test --locked -p hoimin-cli --lib queued_group_cleanup_cannot_signal
cargo test --locked -p hoimin-cli --lib releasing_the_owner_revokes_all_queued_authority
(cd formal/HoiminOracle && lake build '+HoiminOracle.ProcessGroupDispatchModel:o')
```

`process_reap_signal_order.qnt` models hoimin's wait on the same root whose
numeric process group a worker may signal. The wait poll shares the signal
guard and revokes authority before dropping the guard when it collects the
child or sees `ECHILD`. A pending poll or a retryable error leaves authority
available. `ProcessReapSignalOrderUnguarded` allows reaping between the
worker's ownership check and signal. The Rust test checks the guard and
revocation with each of the four wait results.

```sh
cargo test --locked -p hoimin-cli --lib unix_root_wait_polls_follow_quint_authority
(cd formal/HoiminOracle && lake build '+HoiminOracle.ProcessReapSignalOrderModel:o')
```

`process_ownership_interrupts.qnt` checks the retry policy for a Unix root
ownership probe interrupted by a signal. Each retry reacquires the guard and
honors any intervening revocation. Eight interrupted probes end the current
operation with `EINTR`, and a later caller can check ownership again.
`ECHILD` revokes the shared authority. The unbounded variant still expects
another probe after eight interruptions. Rust tests compare the probe count,
the result, and the revocation state with the generated traces. Portable
cleanup retains its signalable group when a probe fails with a retryable
error and returns its recorded result after termination has completed. Linux
cgroup cleanup can still scan members using pidfds after a failed root check.

```sh
cargo test --locked -p hoimin-cli --lib unix_root_ownership_checks_follow_quint_interrupt_policy
cargo test --locked -p hoimin-cli --lib interrupted_group_check_preserves_portable_termination_retry
(cd formal/HoiminOracle && lake build '+HoiminOracle.ProcessOwnershipInterruptsModel:o')
```

`process_ownership_deadline.qnt` adds the cgroup population deadline to the
ownership probe. Under the ownership lock, revocation takes precedence and
each `waitid` attempt needs time remaining. An interrupted probe rechecks
both conditions on reentry. A timeout leaves authority available for a later
attempt. `ECHILD` revokes it, and eight interruptions end the current check.
The legacy variant continues probing once the ownership check has started.
Rust replays the result, attempt count, and lock coverage. Lean verifies the
admission, revocation, and retry conditions.

```sh
cargo test --locked -p hoimin-cli --lib ownership_probe_admission_matches_quint
cargo test --locked -p hoimin-cli --lib cgroup_group_substeps_follow_deadline
(cd formal/HoiminOracle && lake build '+HoiminOracle.ProcessOwnershipInterruptsModel:o')
```

`cgroup_group_handle.qnt` checks the Linux cgroup fallback after the kernel
subtree kill is unavailable. The stopped launcher supplies an optional pidfd
for group signaling. Cleanup verifies current cgroup membership and root
authority before using that descriptor. A missing descriptor, a gone group,
an unsupported group flag, or a failed group signal still allows verified
member cleanup. The group signal error is retained if member cleanup fails
and cleared when the cgroup is confirmed empty. The Lean cleanup corpus
checks both outcomes and their interaction with accounting errors.
`CgroupGroupHandleUsesNumber` targets the process that currently holds the
old numeric identifier. `legacyAbortStep` stops after a denied group signal.
Linux 6.9 selects the process group using the pidfd
when `PIDFD_SIGNAL_PROCESS_GROUP` is provided.
[Linux 6.9 signal implementation](https://github.com/torvalds/linux/blob/v6.9/kernel/signal.c)

The Rust fixture exercises the cleanup adapter with modeled membership,
revocation, PID reuse and kernel responses. The Linux-only test sends
through a real pidfd for a dedicated process group.

```sh
cargo test --locked -p hoimin-cli --lib cgroup_group_fallback_uses_only_the_captured_descriptor
cargo test --locked -p hoimin-cli --lib cgroup_cleanup_protocol_matches_lean_oracle
cargo test --locked -p hoimin-cli --lib pidfd_group_flag_targets_an_owned_linux_group
(cd formal/HoiminOracle && lake build '+HoiminOracle.CgroupGroupHandleModel:o')
(cd formal/HoiminOracle && lake exe generate_cgroup_cleanup --check corpus/cgroup-cleanup.jsonl)
```

`cgroup_launcher_resume.qnt` follows the stopped Linux launcher across cgroup
assignment and resume. The descriptor is captured before assignment and used
to resume the same launcher. An unavailable descriptor permits numeric resume
only after a fresh stop check. A failing descriptor signal ends the attempt.
`CgroupLauncherResumeUsesNumber` sends to the current numeric PID after reuse.
Linux pidfds report exit readiness independently of the numeric PID.
[Linux pidfd documentation](https://man7.org/linux/man-pages/man2/pidfd_open.2.html)

The Rust fixture compares the resume adapter's target and confirmation steps.
Linux process fixtures verify stop, exit observation and descriptor-based
resume. The stop recheck precedes the numeric cgroup membership write. The
model treats each numeric operation and its preceding check as one step.
An external reaper can still race either numeric syscall after the check.

```sh
cargo test --locked -p hoimin-cli --lib resume_launcher_uses_a_pinned_child_or_checks_its_number_again
cargo test --locked -p hoimin-cli --lib reaped_launcher_cannot_be_assigned_or_resumed
(cd formal/HoiminOracle && lake build '+HoiminOracle.CgroupLauncherResumeModel:o')
```

`cgroup_launcher_stop_check.qnt` distinguishes the initial wait for SIGSTOP
from the recheck immediately before assigning or resuming the child. An
interrupted read restarts observation within the same deadline in both modes.
The recheck returns immediately when the child is observed running. The
fixture replays one-step and repeated interruptions through the production
retry loop. [Linux waitid documentation](https://man7.org/linux/man-pages/man2/waitpid.2.html),
[Linux poll documentation](https://man7.org/linux/man-pages/man2/poll.2.html)

```sh
cargo test --locked -p hoimin-cli --lib launcher_stop_check_matches_quint
(cd formal/HoiminOracle && lake build '+HoiminOracle.CgroupLauncherStopCheckModel:o')
```

`cgroup_launcher_pidfd_wait.qnt` follows the kernel's stop observation when a
pidfd has been captured. A supported descriptor wait selects the child by
descriptor. A kernel that cannot wait on a pidfd permits a numeric
observation after checking the captured child before and after it. A lost
child or interrupted descriptor wait returns its error to the caller.

```sh
cargo test --locked -p hoimin-cli --lib launcher_pidfd_wait_matches_quint
cargo test --locked -p hoimin-cli --lib supported_pidfd_wait_observes_the_descriptor_instead_of_the_number
(cd formal/HoiminOracle && lake build '+HoiminOracle.CgroupLauncherPidfdWaitModel:o')
```

`cgroup_probe_cleanup.qnt` models the migration probe's child ownership and
cgroup cleanup across attempts. `ECHILD` releases the child without a signal.
A live child is signaled through its captured pidfd when available. Cleanup
finishes when the child has settled and the final cgroup sweep succeeds.
`CgroupProbeCleanupRetainsLostChild` leaves an unwaitable child pending.

The Rust tests use real Linux children for external reaping and pidfd
termination. The path retry fixture injects sweep results. The model does not
resolve PID reuse between a numeric fallback's ownership check and signal.

```sh
cargo test --locked -p hoimin-cli --lib migration_probe
(cd formal/HoiminOracle && lake build '+HoiminOracle.CgroupProbeCleanupModel:o')
```

`cgroup_probe_reap_wait.qnt` follows the bounded wait after signaling the
migration probe. A captured pidfd can report exit readiness, and the child
handle still confirms reaping or `ECHILD`. Interruptions retry the descriptor
with the remaining budget. If the descriptor wait is unavailable, the
compatibility pause uses at most five milliseconds and at most the time left.
A settled child clears earlier signal errors. When reaping fails, `ESRCH`
leaves the wait error visible, and a substantive signal error takes precedence.
The legacy variant uses the fixed pause and ignores the descriptor.
[Linux pidfd documentation](https://man7.org/linux/man-pages/man2/pidfd_open.2.html)

```sh
cargo test --locked -p hoimin-cli --lib cgroup_probe_reap_wait_matches_quint
cargo test --locked -p hoimin-cli --lib migration_probe_pidfd_wakes_on_exit
(cd formal/HoiminOracle && lake build '+HoiminOracle.CgroupProbeReapWaitModel:o')
```

`cgroup_termination_admission.qnt` follows the hard backend's setup probe.
After the stopped child is confirmed in its private cgroup, setup tests
`cgroup.kill` or, if that fails, sends a signal through the captured pidfd.
Hard mode requires an accepted route and completed cleanup. Reaping the
individual child during cleanup can settle ownership even when both tree
termination routes fail. The legacy variant admits hard mode after that
cleanup alone. The Rust tests compare operation order and confirm that a
settled or pending cleanup preserves the setup failure.
[Linux cgroup v2](https://docs.kernel.org/admin-guide/cgroup-v2.html#core-interface-files)
[Linux pidfd signaling](https://man7.org/linux/man-pages/man2/pidfd_send_signal.2.html)

```sh
cargo test --locked -p hoimin-cli --lib cgroup_termination_admission_matches_quint
cargo test --locked -p hoimin-cli --lib migration_probe_cleanup_preserves_unverified_route_failure
(cd formal/HoiminOracle && lake build '+HoiminOracle.CgroupTerminationAdmissionModel:o')
```

`cgroup_delegated_parent.qnt` models selection of the setup cgroup after
verifying Hoimin's own membership. Without an explicit path it selects the
current group. An explicit path must resolve to the direct parent within
the cgroup2 mount. The mutant accepts more distant ancestors.

```sh
cargo test --locked -p hoimin-cli --lib cgroup_delegated_parent_selection_matches_quint
(cd formal/HoiminOracle && lake build '+HoiminOracle.CgroupDelegatedParentModel:o')
```

`cgroup_controller_setup.qnt` follows enabling `memory` and `pids` in a
delegated subtree. Both must be available. A write enables only the missing
controllers in one command, preserving unrelated settings. If the first
readback still lacks a controller, setup recomputes the command from that
readback and makes one correction. A complete readback is required before
reporting success. Rust fixtures compare the write commands, outcome and
diagnostics to the traces using scripted kernel responses.
[Linux cgroup v2 controller interface](https://docs.kernel.org/admin-guide/cgroup-v2.html#enabling-and-disabling)

```sh
cargo test --locked -p hoimin-cli --lib cgroup_controller_setup_matches_quint
(cd formal/HoiminOracle && lake build '+HoiminOracle.CgroupControllerSetupModel:o')
```

`cgroup_directory_removal.qnt` follows a listed cgroup through a membership
read. `ENOENT` is treated as an empty group only after confirming the
directory disappeared. The mutant treats a missing membership file in a
surviving cgroup as empty. The Linux fixture replays removed, surviving and
populated directories. Lean covers the separate existence-check error.

```sh
cargo test --locked -p hoimin-cli --lib cgroup_membership_read_distinguishes_removal_from_a_missing_file
(cd formal/HoiminOracle && lake build HoiminOracle.CgroupCleanupModel)
```

`cgroup_subtree_removal.qnt` starts after the owned cgroup has been observed
empty. A directory is removed after its children. A removal failure leaves
its ancestors for retry and still allows removal of independent branches.
The first failure remains the reported error. The walk holds paths for
pending directories and active ancestors, with one directory iterator open
at a time. A retry enumerates the surviving tree. The legacy variant stops
at the first removal error.

The model uses a four-directory tree, with faults supplied as removal
outcomes. Lean proves the rules for a list of postorder candidates and
generates four cases. The Linux fixture uses temporary directories and actual
`rmdir` results to compare the Lean and Quint expectations with the attempted
paths, first error, and surviving paths. This fixture uses the internal
post-population removal entry point.

```sh
cargo test --locked -p hoimin-cli --lib cgroup_subtree_removal_matches_oracles
(cd formal/HoiminOracle && lake exe generate_cgroup_subtree_removal -- --check corpus/cgroup-subtree-removal.jsonl)
(cd formal/HoiminOracle && lake exe generate_cgroup_subtree_removal -- --sensitivity)
```

`cgroup_population_deadline.qnt` models admission to each unit of work while
waiting for an owned Linux cgroup to become empty. The kernel kill attempt,
fallback traversal and member checks, population reads, and pauses share a
one-second budget. A new cleanup attempt gets a fresh budget. The pause is at
most ten milliseconds and at most the remaining time. An admitted kernel
operation can finish after the deadline. Directory removal follows a
successful empty observation. Linux internal fixtures drive the production
operations with a synthetic clock and verify that the old code starts work
after expiry or requests too long a pause.

```sh
cargo test --locked -p hoimin-cli --lib cgroup_population_
(cd formal/HoiminOracle && lake build '+HoiminOracle.CgroupPopulationDeadlineModel:o')
```

`cgroup_kernel_kill_deadline.qnt` follows the kernel kill attempt during
population cleanup. Opening the existing `cgroup.kill` file and each write
attempt require separate admission under the same deadline. An interrupted
write can retry only while time remains. Failure to open or write enables
the existing fallback, while an expired admission stops this attempt. Lean
proves the admission bound for arbitrarily many interruptions. Rust
fixtures replay the outcomes and check that the production population
entry point leaves the control file untouched when the budget expires
between the open and write.

```sh
cargo test --locked -p hoimin-cli --lib kernel_kill_deadline_matches_quint
cargo test --locked -p hoimin-cli --lib cgroup_kill_does_not_write_after_deadline_expires_during_open
(cd formal/HoiminOracle && lake build '+HoiminOracle.CgroupPopulationDeadlineModel:o')
```

`cgroup_control_file_deadline.qnt` follows a control file from open to EOF
or a missing-file check. During population cleanup, `cgroup.events` and
`cgroup.type` require separate admission to open and to each read. If opening
or reading a control file yields `ENOENT`, the directory existence check
also needs time remaining. An existing directory keeps the missing-file
error, and a failed existence check reports its own error. Lean proves that
the existence check must be admitted and report absence before the cleanup
can treat the directory as gone. Rust replays interrupted reads and missing
files, and a Linux fixture exercises the population inspection.

```sh
cargo test --locked -p hoimin-cli --lib resource::linux::control_file::tests
cargo test --locked -p hoimin-cli --lib cgroup_events_honors_deadline_during_inspection
(cd formal/HoiminOracle && lake build '+HoiminOracle.CgroupPopulationDeadlineModel:o')
```

`cgroup_group_deadline.qnt` follows the live-root group fallback after
`cgroup.kill` fails. The population deadline is checked before reading
membership, before entering the ownership check, and inside the ownership
guard before sending to the captured pidfd. A timeout at those boundaries
ends the attempt before the member sweep. A root that has lost authority
still permits individual member cleanup while time remains. The legacy
variant continues through the ownership check and signal once the membership
read starts. Linux fixtures replay the expiry and revocation cases through
population cleanup using a synthetic clock.

```sh
cargo test --locked -p hoimin-cli --lib cgroup_group_substeps_follow_deadline
(cd formal/HoiminOracle && lake build '+HoiminOracle.CgroupGroupHandleModel:o')
```

`cgroup_member_deadline.qnt` follows a member after its pidfd open starts
within the population budget. The membership recheck and signal each need
a fresh check of the same deadline. If the deadline has expired, the scan
stops, releases the descriptor, and retains any earlier member failure
alongside the timeout. A recheck that finds the member absent settles that
member. Lean proves the descriptor release and admitted membership rules.
Linux fixtures drive the actual scan with a synthetic clock and temporary
membership files. The legacy model admits the remaining operations once the
open has started.

```sh
cargo test --locked -p hoimin-cli --lib cgroup_member_substeps_follow_deadline
(cd formal/HoiminOracle && lake build '+HoiminOracle.CgroupMemberModel:o')
```

`cgroup_membership_stream.qnt` follows a fixed-buffer scan of `cgroup.procs`.
The scan carries a partial decimal token across reads, validates the entire
file, and remembers whether the requested PID was present. A malformed suffix
prevents authorization even after a match. A later I/O error takes precedence
over malformed data, and an interrupted read is retried. The early-return
variant authorizes as soon as it sees the target. Lean proves that chunk
boundaries do not change the result and that the match flag agrees with
collecting the completed tokens. Rust replays the chunks and read errors from
the traces and exercises a million-digit token with a 4 KiB buffer.

```sh
cargo test --locked -p hoimin-cli --lib resource::linux::membership::tests
(cd formal/HoiminOracle && lake build '+HoiminOracle.CgroupMemberModel:o')
```

`cgroup_membership_read_deadline.qnt` checks admission to each `cgroup.procs`
read during population cleanup. The initial list and both membership
rechecks use the same deadline, including a retry after interruption and the
read that detects EOF. A read admitted before the deadline can complete,
and a timeout before the next read leaves the list unconfirmed. The legacy
variant continues reading after the budget expires. Rust replays the read
attempts and verifies on Linux that a partial listing opens no pidfds. Lean
proves that read attempts stay within budget and that completion requires an
admitted EOF.

```sh
cargo test --locked -p hoimin-cli --lib streaming_membership_read_budget_matches_quint
cargo test --locked -p hoimin-cli --lib partial_cgroup_listing_at_deadline_opens_no_pidfds
(cd formal/HoiminOracle && lake build '+HoiminOracle.CgroupMemberModel:o')
```

`cgroup_member_sweep.qnt` follows one verified member sweep. A failed
membership read skips that group's members. A failed member signal leaves
other candidates eligible. The sweep retains the first error and admits
work while its budget remains. If the deadline stops the
sweep, it also reports the timeout. The legacy steps stop at the first read
or signal error. Rust fixtures replay the visitation order and error results,
and a Linux fixture verifies that a valid child group is still cleaned up
after a malformed membership list in its parent.

```sh
cargo test --locked -p hoimin-cli --lib cgroup_member_sweep_matches_quint
cargo test --locked -p hoimin-cli --lib cgroup_member_sweep_keeps_independent_linux_targets
(cd formal/HoiminOracle && lake build '+HoiminOracle.CgroupMemberSweepModel:o')
```

`cgroup_member_traversal.qnt` follows membership scans during directory
enumeration. A directory's member scan starts once the directory is admitted
within the deadline. A later expired check or invalid entry stops traversal
after the already admitted scans. The legacy step waits for enumeration to
finish before starting any member scan. The Linux walker keeps one directory
iterator open and retires paths from its queue as it expands them. Lean relates
pending directory work to visited directories and proves that expiry and
invalid entries cannot start a visit.

```sh
cargo test --locked -p hoimin-cli --lib cgroup_member_traversal_matches_quint
(cd formal/HoiminOracle && lake build '+HoiminOracle.CgroupMemberTraversalModel:o')
```

`cgroup_directory_entry.qnt` follows an entry after the parent enumerator
has yielded it. Membership traversal checks its deadline before reading
the entry type. If that read returns `ENOENT`, a second admitted operation
confirms whether the entry disappeared. The existence check uses metadata
without following the final component, so a dangling symlink remains an
existing entry. A confirmed disappearance allows the walk to continue.
Lean proves that a classified directory is required for a visit and that
skipping a missing entry requires an admitted absence check. Rust replays
the classifications and tests expiry through the Linux directory walker.

```sh
cargo test --locked -p hoimin-cli --lib cgroup_directory_entry_matches_quint
cargo test --locked -p hoimin-cli --lib directory_entry_after_expiry_does_not_visit_child
(cd formal/HoiminOracle && lake build '+HoiminOracle.CgroupMemberTraversalModel:o')
```

`cgroup_scan_confirmation.qnt` models the population check after a failed
member sweep. Setup and retry sweeps share the existing cleanup deadline. A
fresh `populated 0` observation completes population cleanup. A populated
result or an exhausted budget preserves the sweep error, and a failed read
retains both errors. The legacy variant returns the sweep error before
checking population. The Rust tests cover the first sweep, a later sweep,
and the Linux adapter that reads `cgroup.events`.

```sh
cargo test --locked -p hoimin-cli --lib cgroup_scan_confirmation
cargo test --locked -p hoimin-cli --lib cgroup_confirmation_uses_population_after_a_failed_scan
(cd formal/HoiminOracle && lake build '+HoiminOracle.CgroupScanConfirmationModel:o')
```

`cgroup_threaded_cleanup.qnt` models how cleanup reads process membership
and confirms that the whole subtree is empty. The `populated` flag in the
owned group's `cgroup.events` includes descendants. The compatibility scan
reads processes at their threaded domain and accepts the kernel's unsupported
membership result in its threaded descendants. The mutant requires that
descendant read to succeed.
[Linux cgroup v2 documentation](https://docs.kernel.org/admin-guide/cgroup-v2.html#threads)

The Linux fixture compares population readings with the model. The live
integration test moves a child into a threaded cgroup. Its fallback case
disables writes to the owned root's `cgroup.kill` when run as an unprivileged
delegate.

```sh
cargo test --locked -p hoimin-cli --lib cgroup_cleanup_observes_hierarchical_population
cargo test --locked -p hoimin-cli --test process_handler natural_root_exit_cleans_a_threaded_subtree -- --nocapture
(cd formal/HoiminOracle && lake build '+HoiminOracle.CgroupThreadedCleanupModel:o')
```

`cgroup_root_accounting.qnt` models termination classification and individual
root cleanup. Both read the selected root's counters while it is active. An
inactive root uses its cached violations. The mutant turns an unreadable
sibling's counters into a verdict and cleanup error for the selected root. The Rust
fixture replays the cases against two cgroup directories with real file reads.

```sh
cargo test --locked -p hoimin-cli --lib completing_a_cgroup_root_reads_only_its_accounting
cargo test --locked -p hoimin-cli --lib cgroup_lifecycle_matches_lean_oracle
(cd formal/HoiminOracle && lake exe generate_cgroup_lifecycle --check corpus/cgroup-lifecycle.jsonl)
```

`cgroup_close_accounting.qnt` models the accounting pass before cleanup of a
run's cgroups. A failed read leaves the error available to the caller, and
readable active roots still record their own violations before cleanup. The
mutant skips the remaining reads after the first failure. The Rust fixture
checks the close result and the classifications cached after directory removal.

```sh
cargo test --locked -p hoimin-cli --lib close_preserves_readable_root_accounting
(cd formal/HoiminOracle && lake build '+HoiminOracle.CgroupCloseAccountingModel:o')
```

`cgroup_event_mount.qnt` checks hard-backend setup for the local accounting
options `memory_localevents` and `pids_localevents`. With either option,
setup stops before writing controllers or creating the run cgroup. The Rust
fixture parses complete mountinfo lines and compares the decision with the
trace. Lean also records the observability limit of a local counter.

```sh
cargo test --locked -p hoimin-cli --lib cgroup_event_mount_admission_matches_quint
(cd formal/HoiminOracle && lake build '+HoiminOracle.CgroupEventMountModel:o')
```

`cgroup_terminal_counters.qnt` models the required `oom_kill` and `max`
counters in supervised reads. A zero counter is a valid observation. A
missing or duplicate key rejects the sample and preserves the prior counters.
The Rust fixture replays these cases through the root accounting update.

```sh
cargo test --locked -p hoimin-cli --lib active_sample_requires_exactly_one_terminal_counter
(cd formal/HoiminOracle && lake build '+HoiminOracle.CgroupTerminalCountersModel:o')
```

`git_root_reap.qnt` follows an admitted Git child through the capture wait,
termination check, and cleanup wait. `ECHILD` ends the owned lifecycle with
failed drain evidence at each of these points. A transient wait error retains
the owner for another wait. `GitRootReapRetriesLostChild` repeats the wait after
ownership is lost.

The scripted Rust fixture compares cleanup attempt counts. A Unix process
fixture reaps a real command while Git still owns its capture task and checks
that the resulting drain reports the wait error without consuming its budget.

```sh
cargo test --locked -p hoimin-cli --lib git_cleanup_stops_waiting_after_echild
cargo test --locked -p hoimin-cli --lib git_runner_releases_a_child_reaped_by_another_waiter
(cd formal/HoiminOracle && lake build '+HoiminOracle.GitRootReapModel:o')
```

## Disk monitor join across retries

`disk_monitor_join.qnt` models a timed-out waiter followed by a retry against
the same OS thread join. A funded waiter stays pending until the join completes.
An expired waiter returns without establishing quiescence. A panicked monitor
publishes failed join evidence. `DiskMonitorRefusesPendingRetry` returns failure
before any evidence or expiry.

The Rust replays hold a live scan, time out two waits, and release the scan while
a funded retry is waiting. A separate replay confirms the sticky result after a
thread panic. Lean characterizes the evidence and deadline for each result.

```sh
cargo test --locked -p hoimin-cli --lib timed_out_monitor_join_stays_unjoined_until_the_scan_exits
cargo test --locked -p hoimin-cli --lib panicked_monitor_never_reports_join_success
(cd formal/HoiminOracle && lake build '+HoiminOracle.DiskMonitorJoinModel:o')
```

## Disk monitor sample queue

`disk_monitor_queue.qnt` follows three explicit sample requests through the
monitor's FIFO command queue. If the receiver closes while its command is
queued, the monitor skips that command. After a scan begins, the monitor
finishes it and publishes any disk stop even if the requester drops its
receiver. A stop command ends the thread after earlier work. Requests already
queued behind it lose their reply sender, while requests submitted after
join fail when they try to send.

The fixed histories hold a real monitor thread inside a scripted meter while
their callers cancel a request or queue a stop. They compare replies, the
published stop reason, and the number of completed readings. The model covers
explicit sample commands and policy decisions on completed readings.
`scanCanceledStep` detects starting a scan for a canceled receiver.
Lean's `DiskMonitorQueueModel` proves the dispatch rule for a queue of any
length and shows that canceling a receiver after admission preserves stop
publication from that scan.

```sh
cargo test --locked -p hoimin-cli --lib quint_disk_monitor_queue_preserves_scan_ownership
(cd formal/HoiminOracle && lake build '+HoiminOracle.DiskMonitorQueueModel:o')
```

## Process spawn cutoff

`process_spawn_cutoff.qnt` keeps the total deadline through process setup.
The handler rejects an expired request before setup and checks again inside
the spawn gates. The running child's wait also uses the earlier of the
process-specific timeout and the total deadline. `ProcessSpawnIgnoresDeadline`
permits an expired attempt.

The Rust replay holds the real handler in setup using the paused Tokio clock.
A missing executable distinguishes an attempted spawn from a refused request.
The replay also covers entry expiry and cancellation at the cutoff. Lean proves
that the deadline must be open and the request live at admission.
The [individual reads](#inside-process-admission-checks) separate that
sample from the subsequent spawn call.

```sh
cargo test --locked -p hoimin-cli --lib process_spawn_uses_the_original_run_cutoff
(cd formal/HoiminOracle && lake build '+HoiminOracle.ProcessSpawnCutoffModel:o')
```

## Execution disk sample interruption

`execution_disk_sample.qnt` checks policy samples before guarded dispatch
and after process completion. Cancellation, the run deadline, and an
interrupt can end either wait while the monitor still owns the active scan.
`waitsAfterStopStep` reproduces a sample wait that prevents cancellation.
The shell retires a process completion already received at the second
boundary. A held scan still blocks root removal until the monitor is joined.

Rust replays cancellation against a held monitor in both positions. Other
traces check the deadline, interrupt handling, and healthy and denied
readings. Lean proves admission requires a healthy reading and an open run.

```sh
cargo test --locked -p hoimin-cli --lib cancellation_bounds_a_held_execution_disk_sample
cargo test --locked -p hoimin-cli --lib execution_disk_sample_replays_stop_priority
(cd formal/HoiminOracle && lake build '+HoiminOracle.ExecutionDiskSampleModel:o')
```

## Capacity for cleanup authorization

`cleanup_ready_capacity.qnt` includes the cleanup marker in startup capacity
and fills the workspace before shutdown. The initial marker records the
lease identity in an inactive form. After quiescence, the owner verifies the
reserved file identity and the lease fields, updates one schema byte, and
flushes the marker. An unconfirmed drain or a replaced reservation leaves
the fresh workspace ineligible for immediate janitor reclaim. The old
late-allocation step exceeds the owned-byte limit.

Rust replays successful authorization, unproven quiescence, and replacement
of the reserved file. The tests measure the file extent and run the real
janitor against fresh roots. Lean proves that an admitted reservation covers
any serialized cleanup marker within its projected bound and that the
single-byte update preserves the file length. Startup uses the maximum
decimal lengths of the two lease identifiers in its projection, then writes
their actual lengths. The reserve is included in both startup budgets below.

```sh
cargo test --locked -p hoimin-cli --lib cleanup_authorization_fits_when_owned_capacity_is_full
(cd formal/HoiminOracle && lake build '+HoiminOracle.CleanupReadyCapacityModel:o')
```

## Shell startup root markers

`shell_root_marker_budget.qnt` models startup for the execution and delivery
roots. Admission reserves both leases and both heartbeats, including their
newlines, before either root is published. The projected total must be below
the owned-byte limit and leave strictly more than the free-space reserve.
`executionOnlyBudgetStep` admits the first pair at a limit that excludes the
combined write. The delivery failure scenario covers rollback after the first
root has been published.

Rust replays the admission boundaries and injects a fault at the first lease
creation to verify that a refused startup never reaches that operation. A
refusal keeps the normal JSON Lines start and terminal report without creating
a managed root. The stop message identifies the projected capacity failure.
Lean's `ShellRootMarkerBudgetModel` proves that every prefix of the four
marker writes fits the sampled budget after admission.

```sh
cargo test --locked -p hoimin-cli --lib quint_shell_marker_admission_charges_both_pairs
cargo test --locked -p hoimin-cli --lib shell_admits_both_marker_pairs_before_opening_the_first_lease
(cd formal/HoiminOracle && lake build '+HoiminOracle.ShellRootMarkerBudgetModel:o')
```

## Reduce run root markers

`reduce_root_marker_budget.qnt` covers admission before either the lease or
heartbeat file is created. The projected bytes include both serialized
markers and their trailing newlines. Admission adds the projection to the
owned artifact bytes and subtracts it from the staging filesystem's free
bytes. Equality at either threshold and measurement failure stop the setup.
`missingNewlinesStep` demonstrates why the newlines count toward both limits.

Rust replays the capacity boundaries and verifies that either denial stops
preparation before lease and snapshot creation. Lean's
`ReduceRootMarkerBudgetModel` proves that every prefix of an admitted pair
fits the sampled limits. The projection uses logical file lengths.

```sh
cargo test --locked -p hoimin-cli --lib quint_reduce_root_marker_budget_admits_the_pair
cargo test --locked -p hoimin-cli --lib insufficient_root_marker_capacity_stops_before_creating_the_lease
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceRootMarkerBudgetModel:o')
```

## Reduce workspace copy reserve

`reduce_copy_reserve.qnt` models disk admission before the shared snapshot
and again before the worker copy. The snapshot uses the logical size from
the inventory, and subsequent writes are checked against the same sampled
headroom. Worker materialization takes a fresh reading from the filesystem
that holds the managed workspace. `staleWorkerStep` reuses the snapshot
reading and violates the worker invariant.

The Rust traces exercise the snapshot writer and both capacity decisions,
including equality, a zero-byte copy at the reserve, and source growth.
A runner test sets the saved reserve to `u64::MAX` and verifies that
preparation returns exit 4 before creating the snapshot. A separate
workspace test raises the reserve between stages and verifies that the
worker directory is never created. Size checks use projected logical bytes.
Filesystem metadata and concurrent writers can consume space between samples.
Lean's `ReduceCopyReserveModel` proves that the projections agree with the
live disk policy and that worker admission requires its own sample.

```sh
cargo test --locked -p hoimin-cli --lib quint_reduce_copy_reserve_uses_the_measurement_for_each_stage
cargo test --locked -p hoimin-cli --lib preparation_checks_reserve_before_writing_the_snapshot
cargo test --locked -p hoimin-cli --lib worker_rechecks_capacity_before_creating_its_directory
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceCopyReserveModel:o')
```

## Reduce trial certification at the deadline

`reduce_trial_certification.qnt` compares the reported certification, the
search stop, and the selected best proposal. It assumes an active search with
monotonic completion times and a candidate faster than any previous best.
`falseCertificationStep` uses the evidence check alone and exposes a report
that claims certification at the deadline even though the search rejected it.

The Rust replay supplies completion times one tick before, at, and after
the deadline, plus invalid evidence before the deadline. It exercises the
production trial-recording function and checks the JSON, the stop, and the
best proposal. Reports now include `completed_before_deadline` with the
trial evidence. Lean's `ReduceTrialCertificationModel` reuses the existing
search transition to prove that a late trial is uncertified and preserves
the earlier best. It also proves agreement for eligible, faster trials.

```sh
cargo test --locked -p hoimin-cli --lib quint_reduce_trial_certification_agrees_with_search
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceTrialCertificationModel:o')
```

## Reduce final source integrity

`reduce_final_integrity.qnt` follows final verification of the copied
manifest and the original selected test files. The waiter uses the same
cutoff as cleanup. A proposal needs a successful check accepted strictly
before that cutoff. A completed verification failure supplies exit 3, and
an unfinished verification preserves the earlier stop when one exists.
`unverifiedDiffStep` publishes a diff without an accepted check and violates
the publication invariant.

The Rust replay holds the reader through expiry or an interrupt, then checks
the reported stop and the actual artifact files. An interrupt lets cleanup
release the managed root while the original-files reader is still held. The
reader retains source paths and immutable manifest metadata. It checks the
cutoff between reads, and the waiter can end while filesystem work is still
in progress. Lean's `ReduceFinalIntegrityModel` proves the acceptance
boundary and the stop and publication rules.

```sh
cargo test --locked -p hoimin-cli --lib quint_reduce_final_integrity_gates_the_diff
cargo test --locked -p hoimin-cli --test reduce changed_original_snapshot_suppresses_diff
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceFinalIntegrityModel:o')
```

## Reduce final artifact staging

`reduce_final_artifact_staging.qnt` follows one final artifact as its
worker stages bytes and the caller accepts or abandons the result. The
deadline and first interrupt can stop the waiter during a write. A result
received after the cutoff cannot authorize publication. An earlier
session stop retains precedence over a staging stop. `latePublicationStep`
publishes a late result and violates safety. Dropping the wait signals
cancellation at the next write checkpoint. A post-write capacity measurement
already past its checkpoint can still return a staging receipt. The runner keeps
that receipt for cleanup and blocks final artifact admission until the join.
`measuresAfterDropStep` violates safety by starting a measurement after the wait
has been dropped before its checkpoint.
CI checks all reachable states with TLC.

The Rust replay holds a real final report write after the temporary
file is created, observes a deadline or interrupt, and checks the exit
status and final name before releasing the writer and confirming discard.
The cancellation replays drop the wait during the write and after admission to
the final capacity measurement. They observe the staging file before joining and
verify cleanup after the join. Two replays hold a thread-local probe through
disposal of an unread receipt, with the Tokio runtime active and with immediate
runtime shutdown. A run shares one blocking discard worker across its staged
artifacts. `ReduceFinalArtifactStagingInlineShutdown` violates the disposal
invariant by leaving work on the thread shutting down Tokio.
Capacity checks and staging share the existing finalization cutoff across
the diff and report. The accepted result proceeds to the native publication
operation. The model treats that operation as atomic.
Lean's `ReduceFinalArtifactStagingModel` proves the cutoff, publication
conditions, stop precedence, closure of the next write checkpoint, and routing
of an abandoned receipt to the blocking worker through runtime shutdown.

```sh
cargo test --locked -p hoimin-cli --lib quint_reduce_final_artifact_staging_obeys_stop
cargo test --locked -p hoimin-cli --lib quint_reduce_final_artifact_staging_drop
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceFinalArtifactStagingModel:o')
```

### Staging confirmation after failure

`reduce_staging_confirmation.qnt` follows staging attempts that never hand an
artifact to the publisher. A resolved staging failure or a successful
settlement confirms cleanup. That evidence allows later artifact admission
and root reclamation once other owners have settled. A discard error or a lost
task result leaves the work unresolved. A timeout before completion preserves
the handle for a later join.
`ReduceStagingClearsLostWorker` treats a lost result as cleanup confirmation, and
`keepsConsumedHandleStep` keeps a terminal handle on the retry path. Both
violate the invariant.

The Rust replays inject a worker panic with a failed unlink and an ordinary
discard error. They exercise the real report and root cleanup gates. Two
runner fixtures check repeating a terminal failure and joining after an
earlier timeout. Lean models the confirmation state shared by the gates.

```sh
cargo test --locked -p hoimin-cli --lib quint_unconfirmed_staging
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceFinalArtifactStagingModel:o')
```

## Reduce final artifacts

`reduce_final_artifacts.qnt` starts after execution and cleanup establish the
session outcome. It models publishing the certified diff, publishing the
report, and rolling back the new diff when the report fails. The session
stop survives either publication error. When the session completed normally,
the first publication error supplies the exit code. Existing files survive
collisions. `replacesStopStep` changes the baseline failure from 2 to 3 and
violates the stop invariant.

Rust replays both publication steps with real files and injects measurement
and rollback failures. A published report records a diff failure in
`diff_publication_error` and keeps the session stop if one exists. When the
report is unavailable, stderr carries the original stop and the publication
error. The public CLI test makes a baseline fail while a competing report
exists and checks exit 2, the diagnostic, and the existing file. Lean's
`ReduceFinalArtifactsModel` proves the exit precedence and preservation of
existing destinations. It also proves that a newly written diff can remain
without a new report only if its rollback failed. The models take each
publication outcome as input and assume one settled ownership epoch for the
output directory.

```sh
cargo test --locked -p hoimin-cli --lib quint_reduce_final_artifacts_preserve_the_stop
cargo test --locked -p hoimin-cli --test reduce report_failure_preserves_a_diff_the_session_did_not_publish
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceFinalArtifactsModel:o')
```

## Reduce final publication receipts

`reduce_final_publication.qnt` follows publication of `proposal.diff` and
`report.json` for a normal or stopped session, including a setup failure. It
distinguishes a queued worker from a filesystem operation already admitted when
the session reaches its cutoff or observes the first interrupt. The worker may
still be running or may already have finished when the stop takes precedence
over its receipt. If the session loses the report receipt, it keeps the diff
that report may reference. If it loses the diff receipt, it withholds the
report. A definite report failure allows rollback within the shared cutoff.
The prior exit code takes precedence.
CI checks the model's reachable states with TLC. Treating completed but unread
receipts as definite failures lets the mutant roll back an installed report's diff.
`blocksOnPublicationStep` violates the stop bound and
`rollsBackUnconfirmedStep` violates the reference invariant.

An installation receipt includes the cleanup result for its staging name.
The session keeps the installed report and its diff if removing the report's
staging name fails. `treatsAliasFailureAsRejectionStep` demonstrates that treating
this cleanup failure as rejection would remove a referenced diff.

Rust replays pause the worker before or after admission and exercise a competing
report installed immediately before admission. Two replays make the completion
and stop ready together and check which result the session observes. Lean's
`ReduceFinalPublicationModel` shows that completed report installation keeps its
diff either way, and completed failure permits rollback only once observed. It
also proves the behavior for an unconfirmed diff and the exit precedence.

```sh
cargo test --locked -p hoimin-cli --lib quint_reduce_final_name_
cargo test --locked -p hoimin-cli --lib quint_reduce_setup_final_name_
cargo test --locked -p hoimin-cli --lib quint_reduce_final_alias_failure
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceFinalPublicationModel:o')
```

## Reduce final artifact generation

`reduce_final_artifact_render.qnt` covers generation of the final diff and report
before disk admission and staging. The session can stop while a generator is
held. A diff abandoned after an interrupt leaves room for a report within the
shared cutoff. A report abandoned after this session published its diff triggers
rollback while time remains. At the cutoff the published diff can remain, and
an earlier stop retains its exit code. The separate rollback models cover
concurrent replacements and unfinished I/O. `waitForRendererStep` delays a
deadline while rendering and violates the invariant.

The Rust replays hold the generators across the deadline or first interrupt.
They check the exit code, a report that records a stopped diff, and preservation
of a preexisting diff. Generators run away from the session and share the cutoff
used for final source checks and staging. Each generator creates bytes in memory
and owns no artifact path. Lean's `ReduceFinalArtifactRenderModel` proves the
acceptance boundary, stop precedence, and file-ownership conditions for rollback.

```sh
cargo test --locked -p hoimin-cli --lib quint_reduce_final_render_obeys_stop
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceFinalArtifactRenderModel:o')
```

`reduce_final_read_wait.qnt` models dropping the wait shared by final integrity
checks and artifact generation. The session cancels queued work and closes the
checkpoints in a running worker. A native read or computation past its last
checkpoint can finish, and its result has no waiter to accept it. TLC explores
all reachable states of this model. `keepsWorkingStep` lets the worker pass the
checkpoint after the wait is dropped and violates `Safety`.

The Rust replays hold either the blocking queue or a real renderer at its next
checkpoint, drop the wait, and compare the result with the Quint traces.
The model also covers completion past the last checkpoint.
The `ReadWait` section of `ReduceFinalIntegrityModel` proves the checkpoint
and late-result rules.

```sh
cargo test --locked -p hoimin-cli --lib quint_reduce_dropped_final_read
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceFinalIntegrityModel:o')
```

## Reduce diff rollback after a concurrent replacement

`reduce_diff_rollback.qnt` distinguishes an earlier inspection of the public
name from the file actually captured for rollback. Removal requires the identity
of this session's diff. A captured replacement is restored when the public name
is empty. A collision preserves the new public occupant and the captured file.
`checkThenUnlinkStep` deletes the public name after inspection and loses the
replacement.

The Rust replays replace the diff before and after the initial inspection. On
Unix, rollback moves the current entry to a private directory before checking its
identity and removing it. The restoration replay observes a public-name collision
and checks the recovery path in the error. The model assumes exclusive access to
the private rollback directory. On Windows, rollback checks the file identity and
removes through the same handle. Lean's `ReduceDiffRollbackModel` proves the
preservation of both files and the original stop.

```sh
cargo test --locked -p hoimin-cli --lib quint_diff_rollback
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceDiffRollbackModel:o')
```

## Reduce diff rollback deadline

`reduce_diff_rollback_deadline.qnt` follows a waiter across the original shutdown
cutoff, a first interrupt that shortens it, and a rollback worker that can outlive
the waiter. Expiry or dropping the wait before admission leaves the public name
alone. An admitted claim can finish after the waiter returns or is dropped.
On expiry, the waiter describes such an outcome as unconfirmed and identifies the
reserved recovery name on Unix. `waitsPastCutoffStep` leaves the waiter blocked
after the cutoff. `claimsAfterDropStep` acquires a claim after the wait has been
dropped and violates the public-name invariant.
CI checks all reachable states with TLC.

The Rust replays hold the worker before and after it moves the file across
expiry or a dropped wait. They check the primary exit, the possible recovery
path, and the public name after the worker resumes. A blocked filesystem
operation can outlive the CLI process. `ReduceDiffRollbackDeadlineModel` proves
the cutoff bound, interrupt shortening, closure on a dropped wait, and recovery
of a captured replacement.

```sh
cargo test --locked -p hoimin-cli --lib quint_diff_rollback_deadline
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceDiffRollbackDeadlineModel:o')
```

## Reduce setup failure reports

`reduce_setup_report.qnt` follows the original stop through disk admission,
staging, post-write measurement, and exclusive publication. Admission accounts
for the output directory and any settled retained workspace. Unresolved
workspace ownership suppresses the report. The stop code survives any report
outcome. `unsafeReportStep` bypasses the ownership check and `ignoreCutoffStep`
keeps staging after a deadline. Both violate the invariant.

The Rust replays exercise the saved free-space floor, the combined owned-byte
limit, destination collisions, and rollback after a measurement error. Report
staging uses the cutoff established during preparation rollback. Replays also
cover expiry before admission and deadline or interrupt during a held write.
The caller returns the primary stop and delegates disposal of any staged copy.
The public CLI test forces preparation to exceed the workspace limit and checks
whether the saved free-space floor lets it write `report.json`. Lean's
`ReduceSetupReportModel` proves that an observed stop can only shorten the
cutoff, and that stopped delivery preserves the primary exit code and any
existing report. The models treat final publication as an atomic step.

```sh
cargo test --locked -p hoimin-cli --lib setup_report_
cargo test --locked -p hoimin-cli --test reduce setup_failure_report_respects_saved_disk_reserve
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceSetupReportModel:o')
```

## Reduce preflight capacity stops

`reduce_preflight_failure.qnt` distinguishes the saved copy limit, the saved
owned-workspace limit, and workspace I/O failure. A limit stops the command
with exit 4, and I/O failure stops it with exit 3. `collapsesLimitStep`
reproduces an earlier implementation that returned 3 for a capacity limit.

The public CLI replays both saved limits and checks the report, exit code,
and absence of test executions. An internal fixture checks the I/O failure
classification. A separate CLI test exercises an exhausted free-space reserve
at root creation and confirms it also blocks the setup report. Lean's
`ReduceSetupReportModel` proves that the capacity stop survives report
failure and that I/O retains exit 3.

```sh
cargo test --locked -p hoimin-cli --test reduce saved_preflight_limits_report_capacity_stops
cargo test --locked -p hoimin-cli --test reduce saved_reserve_stops_root_creation_and_report_publication
cargo test --locked -p hoimin-cli --lib quint_reduce_preflight_io_remains_an_infrastructure_failure
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceSetupReportModel:o')
```

## Reduce artifact capacity boundaries

`reduce_artifact_capacity.qnt` projects the write into owned bytes and every
measured filesystem's free space. Equality at either threshold is a stop,
consistent with live disk monitoring. The named histories cover one byte
of headroom, exact owned bytes, exact free-space reserve on a second
filesystem, unsigned overflow, and missing measurements. `inclusiveStep`
exposes the old owned-byte equality decision.

Rust replays the histories through the admission helper used for setup
reports, execution output, and final artifacts. Lean's
`ReduceSetupReportModel` proves that the projected thresholds agree with the
live policy, including exact-limit rejection. A public CLI reproduction
found that the inclusive comparison wrote a 308-byte setup report under a
308-byte workspace limit.

```sh
cargo test --locked -p hoimin-cli --lib quint_reduce_artifact_capacity_uses_live_disk_thresholds
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceSetupReportModel:o')
```

## Reduce final-confirmation time reserve

`reduce_confirmation_reserve.qnt` checks that the remaining time strictly
exceeds three times the sum of the original and reduced sample maxima, plus
20 percent of that amount rounded down to a nanosecond. It covers one tick
below, at, and above the reserve, plus an input whose reserve exceeds `u64`
nanoseconds. `narrowedStep` detects an erroneously admitted wide input.

Rust replays the numeric decisions through the helper the search calls before
trial and confirmation. The wide case uses synthetic measurements, with no
delay or resource allocation proportional to the inputs. It found that the
old conversion capped the reserve at `u64::MAX` nanoseconds, below the actual
reserve. Both checks now compare `u128` nanoseconds. Lean proves the exact
and one-tick-above rules and that the reserve fits in `u128` whenever the
measurements fit in Rust `Duration`.

```sh
cargo test --locked -p hoimin-cli --lib quint_reduce_confirmation_reserve_preserves_full_nanoseconds
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceConfirmationReserveModel:o')
```

## Reduce shutdown cleanup authorization

`reduce_shutdown_cleanup.qnt` separates process drain from disk monitor join
and cleanup. It represents lost process-reap evidence, lost output-drain
evidence, backend close failure, and an expired cleanup budget. A joined monitor
still leaves the root retained when any drain evidence is missing.
`prematureReadyStep` authorizes early janitor cleanup with missing evidence.
`ReduceShutdownEarlyRemoval` deletes the children after process drain while the
monitor can still be scanning. Both variants violate `Safety`.

The Rust replays check worker and spool paths after a successful drain, an
injected loss of process-reap evidence, a held scan, and an expired deadline.
The runner releases children for removal through the root after joining the
monitor. If the budget has already expired, the ready marker can authorize
later janitor cleanup once quiescence holds. The model assumes an admitted
root removal succeeds and covers output-drain and backend errors without a
native fault fixture. The age-based janitor policy is outside this model.

Lean proves that removal requires all three parts of drain evidence, monitor
join, and available budget. Unjoined-monitor and expired-budget transitions
preserve the children across every Boolean combination.

```sh
cargo test --locked -p hoimin-cli --lib quint_reduce_shutdown_requires_quiescence_before_cleanup
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceShutdownCleanupModel:o')
```

## Reduce workspace cleanup I/O

`reduce_root_cleanup_io.qnt` separates the recovery marker and deletion worker
from the waiter that observes shutdown. Children are released only after a
quiescent drain, monitor join, and pending operation joins. At the shared cutoff
or when the wait is dropped, in-flight cleanup is unconfirmed and disk
measurement is refused. A late marker can authorize a janitor. An admitted
claim or deletion can finish. Starting a deletion requires a live wait and time
remaining, even when the earlier claim has settled.
The first interrupt can shorten the cutoff. `waitsForIoStep`,
`readsWhilePendingStep`, and `claimsAfterDropStep` violate the invariants.
TLC checks all reachable states and finds a counterexample in
`ReduceRootCleanupIoRemovesAfterDrop`, which starts deletion after a dropped wait.

Rust replays hold the marker or the pre-claim operation across the cutoff, and
send a first interrupt while cleanup is held. The dropped-wait replays pause
before the marker or after the root has been renamed for deletion. They check
that payload bytes survive and measurement and duplicate cleanup are refused.
The tests then run the janitor against the remaining active or claimed root
after the worker and runner release ownership. Lean's
`ReduceRootCleanupIoModel` proves the measurement and admission rules for an
expired or dropped wait.

```sh
cargo test --locked -p hoimin-cli --lib quint_root_cleanup_io
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceRootCleanupIoModel:o')
```

## Reduce finalization stop evidence

`reduce_finalization_stop.qnt` records an existing stop, process drain
failure, and cleanup failure in observation order. The first available reason
determines the exit code. `losesStopStep` replaces a capacity stop with a
later drain failure. Lean proves that reporting retains the primary reason
and every later diagnostic in order.

Rust replays the six recorded scenarios and exercises the real runner with
unproven process reaping and a failed cleanup marker. Reduce reports later
failures in `finalization_errors`. If report publication fails, its returned
diagnostic includes those failures.

```sh
cargo test --locked -p hoimin-cli --lib quint_reduce_finalization_keeps_the_primary_and_ordered_diagnostics
(cd formal/HoiminOracle && lake build '+HoiminOracle.ReduceFinalizationStopModel:o')
```

## Generated testing and fuzz

Literal rstest histories extend to proptest command sequences (256 cases per
property, up to 127 operations), including arbitrary u64 counters, zero, MAX and
boundary values beyond the finite models. One test invocation checks one history;
loops and branches stay in drivers and test oracles. Shipping APIs are unchanged.

```sh
mkdir -p fuzz/corpus/report_lifecycle
cargo +nightly-2026-12-27 fuzz run report_lifecycle \
  fuzz/corpus/report_lifecycle fuzz/seeds/report_lifecycle -- \
  -max_total_time=30 -max_len=4096 -timeout=5 -rss_limit_mb=1024
```

Use `disk_lifecycle` to check the disk lifecycle laws (first byte: owned-root mask,
then 17-byte commands with a tag and two full-width u64 fields, capped at128).
Its committed seeds include failed drains, deferred delivery and boundary readings.
Use `budget_ledger` and its corresponding directories to fuzz the reservation
journal. `report_sequence` remains the existing JSON wire-format target;
`report_lifecycle` adds arbitrary command histories against the independent
journal. Both targets are discovered by `tools/ci_fuzz.py`, which retains the
campaign deadline, bounded saved corpus, RSS and per-input timeout. The private
completion ledger is exercised by PBT instead of adding a shipping test API.

Budget commands occupy 10 bytes (tag, kind, little-endian u64), capped at 256.
Report commands occupy 19 bytes (tag, run, mutant, event u64, identity u64), capped
at 128. Incomplete trailing commands are ignored. Generated corpus is separate
from committed seeds. The fuzz harness's optional `contracts` feature forwards
the production feature and selects the corresponding invalid-event handling.

## References

- [Quint CLI](https://github.com/quint-co/quint/blob/v0.34.0/docs/content/docs/quint.md)
- [TLC](https://github.com/tlaplus/tlaplus/tree/master/tlatools)
- [Initial ledger design and evidence](../../docs/development/work/quint-budget-ledger/review.md)
- [Expanded design](../../docs/development/work/quint-state-machines/design.md)
- [Implementation plan](../../docs/development/work/quint-state-machines/plan.md)
- [Expanded review and evidence](../../docs/development/work/quint-state-machines/review.md)

- [Cleanup/ownership design and verification](../../docs/development/work/quint-finalization/review.md)
