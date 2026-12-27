# Database isolation decision (#1268)

## Design questions and recommended decisions

**Round 1. What is the unit of isolation?** A test command owns its mutable
state until all writers stop. Reusing a worker does not confer permission to
reuse dirty state. Test this with a disposable SQLite row, two workers and
two mutations. Separate concurrent overwrite from serial residue. Compare
candidate IDs and observations, not completion order or just the score.

**Round 2. Who restores it?** Use workspace reset for a closed database
file. For external services, hoimin controls the lifecycle and the project
implements three commands. A successful create or reset certifies an
equivalent seed. One baseline is sufficient only if data, configuration
and test semantics agree across all workers. The baseline worker must
reset before testing its first mutant.

**Round 3. What if a transition fails?** Quarantine incomplete creation
and failed reset. Stop scheduling and report an infrastructure error.
Cancellation closes admission, including between hook and test. Destruction
requires process and output drain and an independent cancellation token.
A project must additionally stop external writers that the backend cannot
observe. An ordinary test exit cannot identify setup failure.

**Round 4. What should hoimin own?** Publish one opaque handle per active
worker. Reserve it before creation, so partial allocations receive cleanup.
Retain it across workspace resets. Generate fresh handles on resume.
Keep database names, migrations, queues and optional Compose configuration
in the project. Compose alone cannot choose a seed or route connections.

**Round 5. Which tests pay for setup?** Select one named environment for
a run or plan. Plain runs skip hook configuration entirely. The saved plan
selects the same commands during verification. Require an explicit list
of files, including an empty list for self-contained commands, so the
project records dependency decisions beside the commands.

**Round 6. What does the name select?** Simon Stewart’s
[Test Sizes](https://testing.googleblog.com/2010/12/test-sizes.html)
(Google Testing Blog, December 13, 2010) is the source for the Small,
Medium and Large classification and the rationale for isolating test
state across execution orders. Both Medium and Large tests may use a
database, so size alone cannot identify the required service. Hoimin's
`--environment NAME` selects a project-defined resource setup. The CLI
leaves test selection to the test command. The examples use `database`
and `queue` as arbitrary names.

## Design review

The initial recommendation to preallocate a resource per command scored
5/8 (6.25/10) on re-evaluation. It made every caller understand candidate
selection, baseline mapping, cancellation and resource ownership. Its
storage requirement grew with the number of mutants. A worker number alone
also leaves callers responsible for separating failed setup from test exits.

The revised interface hides dispatch, reuse, interruption and failure
classification in one pool. The project needs only a resource name and
three operations. A different database implementation can preserve all
three contracts. For N mutants on W active workers, the uninterrupted
path uses W resources and N + 1 + W hook processes. A costly reset can
dominate short tests. Use workspace copies for self-contained files.

A second review scored automatic activation 6/8 (7.5/10). Change
isolation and interface documentation failed. Adding a service to a
project could break unit tests. Moving a script required editing every
invocation. The pool read supervisor counters directly and managed
shutdown invalidated a promise that the handler could be reused.

The current design addresses those findings. The configuration reader
resolves only the selected name and binds the exact project bytes.
The fingerprint resolver treats declared paths like other exact files.
Changing a script and its declaration leaves the CLI invocation stable.
The process handler owns cancellation, counters and deadlines. It
authorizes destruction after all tracked activity settles with intact
reap and output evidence. The pool owns the lease registry and the
one-way admission gate. Execution finalization combines command drains
and routes service errors through the cleanup receipt or fallback path.

A follow-up review found two remaining problems with change isolation
and the shutdown contract. The hook builder used cwd to calculate the
worker root, then changed cwd. The pool consumed all leases before knowing
whether destruction had even started. A second observation could report
success after a failed release. Hook construction now takes both paths
explicitly. The pool owns shutdown and retains a result for each ID.
The process handler supplies stop evidence and owns supervised tasks.
The [disposal replay](#disposal-replay) checks the resulting contract.

The fingerprint still covers the complete project file. A comment or an
edit to an unselected table invalidates the plan. A hook can read other
project settings, so narrowing that input would require an explicit
contract for dependencies outside the selected table.

Hooks run trusted project code outside the mutated workspace. Success
must certify real service readiness. The project still owns crash recovery,
external writers and a complete dependency list. Fingerprinting checks
inputs during preparation and preflight. It cannot freeze project files
while commands execute. See the [operating guide](../../../user/guides/usage.md#tests-that-use-a-database-or-queue).

## Correspondence and scope

| Premise or observation | Model | Public exercise and evidence | Mode |
| --- | --- | --- | --- |
| Baseline and serial reuse | Seed, writer, readback | One worker, same root, SQLite row before and after commit | strict |
| Overlapping commands | Overwrite between write and read | Two roots, ordered commits and readback via barriers | strict |
| Independent fresh resources | Private cells | Copied database or preallocated files, same IDs and statuses | strict |
| Interrupted dirty writer | Timeout, reset, next start | One worker, committed row, CLI timeout, next row | strict |
| Nonzero setup exit | Raw observation | Wrapper exits before testing, JSONL status | strict |
| Reported results and raw terminations | Distinguish the probe's intended exit from a timeout. A failed baseline and a synthetic result have no mutant exit | Compare run identity, baseline, candidate events, probe exits and recorded terminations | strict |
| Run summary after teardown | Only delivered results and scheduler closures count. Failed cleanup can change the exit without changing a score | Check every count and the score from the two-candidate fixture, including an absent denominator, timeout, failure and interruption | strict |
| Candidate announcements and completions | Barriers keep both probes active before either returns. One worker processes the two selected commands serially | Compare the order of candidate identities to the permitted report sequences, including reverse announcements and returns | strict |
| Active report identities | At common observation points, a worker with an announced mutant owes the matching report | Change the returning worker or finish a run before disposal while each individual model still accepts its local state | model-only |
| Scheduler closures and completion order | The logged statuses permute the delivered statuses plus a stated number of unexecuted selections | Prove the score, kill count, total and effect of closures for arbitrary accepted histories, assuming that correspondence | model-only |
| Explicit selection | Plain, absent or named | Unselected run with invalid TOML, unknown name rejected before provisioning | strict |
| Replay identity | Project, hook and seed digests | Change each independently, verify rejects all three before dispatch | strict |
| Managed setup and reuse | Reserve, seed, launch, dirty | Ordered per-ID hook calls and committed rows, serial and parallel | strict |
| Partial create and reset failure | Quarantine | Exit 75 from each hook, no affected test, diagnostic, destroy | strict |
| Hook timeout and cancellation | Closed gate, reap | Sleeping reset, local timeout or Unix SIGINT, cleanup call | strict |
| Destruction failure | Leaked | Nonzero destroy exit after releasing the fixture, incomplete report | strict |
| Lost drain evidence | Quiescence prerequisite | Injected missing reap or output evidence, no child receipt across drains | internal-fixture |
| Lost observer | Independent task ownership | Drop waiter before and after child startup, compare successive reports | internal-fixture |
| Same-worker contention | Claim under the registry lock, publish before releasing the lifecycle | Pause a real hook or test, race a second request, compare effect IDs, receipts and lease states | internal-fixture |
| Shutdown during supervisor destruction | Separate request guards, the detached supervisor and the sampled lifecycle count | Pause the blocking destructor, seal the pool, check both drain flags, registration and starts per ID | internal-fixture |
| Registration order and ownership | A waiting future can leave before or after transfer | Poll in reverse order, detach a winner, keep an old result unread through reset, compare the live count | internal-fixture |
| Registration coverage of the pool | Each reservation has an active ticket until publication on normal task return | Project histories onto the lifecycle and reuse proofs, including the interval between publication and guard release | model-only |
| Interrupted owned task | Guard loss before publishing the lease state | Stop a test runtime with no active child, preserve the handler, inspect join failure, reservation and destroy receipts | internal-fixture |
| Effective state after interruption | A retained reservation with no surviving owner blocks reuse and can still owe a destroy | Compare reservation decisions and the drain table before and after projecting the lost publication | model-only |
| Creation ownership and cleanup metadata | The first successful claimant supplies the retained hook request | Vary effect ID, run, limits and command directory across calls on the same private pool, compare the stored request and actual child receipts | internal-fixture |
| Inherited names and binding order | Remove all variants of reserved keys before binding the current handle | Supply mixed-case names to worker metadata construction, inspect the resulting map and the child environment | internal-fixture |
| Handle identity | A fresh name is assigned once per acquired worker | Check name preservation and attribution across resets and refreshed cleanup attempts, assume fresh draws are distinct | model-only |
| Finite histories of competing calls | Account for every ticket action, including skipped work and task loss | Check prefix lengths and the maximal schedule against independent Quint state observations | model-only |
| Shutdown after dispatch stops | A sealed worker table can reach a quiet observation using existing requests | Project interleaved losses and publications to ordered drain loads and identify the evidence still required | model-only |
| Task loss and late registration between counter loads | Losing an owner requires a fresh poll. A new submission would violate the stopped-dispatch premise | Inject task loss or deliberately register across the first load in a private handler, observe the actual cleanup registration | internal-fixture |
| Dispatch and registration identity | Match the ordered insertions of the cancellation gate to submitted tickets by effect ID | Use the shell scheduler audit for both finalization paths, check when publication rules out a late registration | model-only |
| Context routing | A configured pool receives only baseline and mutant worker requests | Compare actual registrations, direct child receipts, managed errors, reservations and shutdown outcomes for the same contexts | internal-fixture |
| Selection to disposal | Project each assigned worker separately after admission | Associate the first actual issuer and the funded destroy table with one selection history, keeping other supervisor activity as additional evidence | model-only |
| Reuse after a sticky supervisor failure | Two ordered completion loads per holder, with failures interleaved across workers | Bound later reservations per worker and track the last possible reusable reply | model-only |
| Loss before a reset or a first create | A failed supervisor flag is independent of registry admission | Inject loss across real hook and test barriers, check child starts, later refusals and repeated shutdown | internal-fixture |
| Missing cleanup publication | A destroy task disappears before spawn or after starting. Its waiter and the registered activity have separate lifetimes | Compare the physical receipt with retry ownership and supervisor counts. Keep startup as a separate observation | model-only |
| Cleanup task loss while retaining the handler | The runtime owning a destroy is dropped at a controlled entry or post-reap barrier | Observe the retained issue, guard and child counts, a deferred peer, and subsequent funded drains | internal-fixture |
| Backend close and cleanup registration | A funded close follows a quiet observation after a complete registry walk or loss of supervisor evidence | Connect the refreshed cutoff, the owner's clock and authorization of any subsequent destroy | model-only |
| Close still running after a waiter leaves | The close permit can outlive the shutdown owner | Hold a real backend close in a private pool, inspect registrations, pending issues and further close attempts | internal-fixture |
| Cancellation while close is queued | A cancelled job can keep the permit until its closure is destroyed | Block the only worker thread and compare lock availability, reports and backend calls after cancellation or expiry | internal-fixture |
| Accounting for the close permit | Submission, cancellation, disposal of the queued job, entry and return are separate events | Compare accepted histories with permit ownership and the retained environment report | model-only |
| Report stability on infinite retries | A cutoff changes one waiting entry back to deferred, even when a later caller sees the same report | Compare the payload at every transition with sparse observations and distinguish physical settlement from lack of live work | model-only |
| Sparse worker keys at handoff | The registry enumerates its allocated keys in worker order | Recover exactly one issuing ticket per key, characterize sufficient bounds and relate each reported issue to its original handle | model-only |
| Multi-worker cleanup ordering | A reset cannot replace the destroy request and a clean receipt drops a row | Compare sparse workers, call order, retained payloads and filtered errors in the real pool | internal-fixture |
| Task loss during a synchronous registration walk | Guard drop does not require the registry mutex | Compare visible issues, authority and activity after a complete walk with one abstract grant. Test the temporary zero during the walk. | model-only |
| No callback at spawn | A shutdown runtime can discard a submitted future without polling it | Enter an already stopped host from a private test and check guard release, physical issues and later grants | internal-fixture |
| Successful preparation and private writes | A seed restores the database cell before the next launch | Project the managed worker steps to the isolation model and preserve readings across peer steps | model-only |
| Preallocated database and managed handles | A pre-seeded cell has no separate allocation step. The common schedule resets worker zero before admitting a peer | Replay complete database snapshots using worker labels and compare the running set, dirty cells, timeouts, scores and release on common schedules | model-only |
| Receipt coverage | Each launched test in the public fixture writes its receipt before returning or sleeping | Compare the exact set of receipt files, run, root, candidate, initial row and readback against the generated cases | strict |
| Absent or unexpected fixture record | The fixture cannot account for a scheduled observation | Reject the missing or extra file before comparing a semantic result | infrastructure-error |
| Hard crash, untracked writer | Project recovery | No injection of a remote leak or unobservable writer | outside model |

The pool in `crates/hoimin-cli/src/process/environment.rs` represents
creating, resetting, ready and running as one exclusive reservation held
by the owned lifecycle. An available lease is dirty. Only a successful
preparation permits the test spawn. A failed reservation stays unavailable.
Shutdown seals reservations before waiting and retains the registry. The
handler checks lifecycle, process and output counters before destruction
and checks them again before closing the backend. A failed destroy carries the successful
workspace release through `RunEvent::EnvironmentCleanupFailed`.
Preparation errors use the existing effect failure path. They produce no
executed verdict. The machine still gates file reuse on `ResetWorker`.

Quint models shared memory. Each worker has a phase and the database records
the last committed writer. A command samples the seed, writes, then reads.
These operations may interleave. Baseline restoration precedes mutant dispatch.
Timeout ends a writer without undoing its commit. Time is abstract. Service
equivalence, complete writer drain, unique ownership across invocations and
deterministic tests are assumptions. No remote rollback, Docker, resource
enforcement, or proof of SQLite or Rust internals is implied.

## Experiment and decision

The original controls below compare copying and preallocation with unsafe
sharing. They establish the need for isolation and a separate setup
failure channel. The managed replay exercises the resulting CLI protocol.

Run the following from the repository root with Python 3.14, the repository
Rust toolchain and the development dependencies. The probe opts into the
portable best-effort memory policy. The PostgreSQL runs additionally require
Docker Compose and a PostgreSQL 18 image. Only SQLite runs in CI.

```sh
cargo build --locked -p hoimin-cli --bin hoimin
python tests/fixtures/database_isolation/test_managed.py
python tests/fixtures/database_isolation/replay.py target/debug/hoimin
python tests/fixtures/database_isolation/managed.py target/debug/hoimin
python tests/fixtures/database_isolation/replay.py target/debug/hoimin --postgres
python tests/fixtures/database_isolation/managed.py target/debug/hoimin --postgres
cargo test --locked -p hoimin-core --test machine -- baseline_restoration reset_failure_is_fatal baseline_success_requires_owned_restoration
```

The adapter [replay.py](../../../../tests/fixtures/database_isolation/replay.py)
saves a new plan for each configuration and requires the same two IDs
across all schedules. It checks the run, command receipts, worker roots,
baseline, exit, completion, both readbacks and per-ID outcomes. Missing
receipts or unexpected exits invalidate the experiment. The optional
[Compose file](../../../../tests/fixtures/database_isolation/compose.yaml)
has no host mount, published port or external network. The adapter runs
`psql` inside its own container. It prints the unique project name before
startup and requests removal of that project's disposable volumes in
`finally`. Forced termination can still require manual cleanup.

At (1, 0), changing A from x + y to x − y preserves the first result.
Changing B from y + x to y − x changes the second. The fixture starts at
0. Writers 1, 2 and 3 represent the baseline, A and B. Parallel schedules
force A to commit before B writes and A to read after B commits. No sleep
or database lock error determines their order. Serial residue never uses
a second worker.

| Schedule | Jobs | A before → after | B before → after | A / B | Backends |
| --- | ---: | --- | --- | --- | --- |
| Serial, clean | 1 | 0 → 2 | 0 → 3 | survived / killed | both |
| Copied fixture | 2 | 0 → 2 | 0 → 3 | survived / killed | SQLite |
| Preallocated external copies | 2 | 0 → 2 | 0 → 3 | survived / killed | both |
| Shared, reset per command | 2 | 0 → 3 | 0 → 3 | killed / killed | both |
| External, no reset | 1 | 1 → 2 | 2 → 3 | killed / killed | both |
| A times out after commit | 1 | 0 → 2 | 0 → 3 | timeout / killed | SQLite |
| A exits 75 before testing | 1 | 0 → 0 | 0 → 3 | killed / killed | SQLite |

All baselines observed 0 → 1 and passed. The timeout run exited 4. Even
the setup control exited 0 at run level. Its raw kill is unusable.
These are matches to the Lean schedules, including intentionally unsafe
controls. There are no outstanding mismatches in the exercised cases.
The controls demonstrate misuse of shared state and the limit of exit
classification. They do not establish a defect in workspace restoration.

Local observation on macOS ARM64 with the debug CLI from `80a0d564`,
the replay at `36e2d86d`, Python 3.14.10 and PostgreSQL 18.7. One run took
0.002 s to prepare three external SQLite copies and 0.161 s to verify.
PostgreSQL preparation took 0.460 s for the template and three private
copies versus 0.336 s for the template and one shared database. Verification
took 0.506 s and 0.718 s respectively. These wall times include client
processes and barriers, exclude Compose startup and teardown and do not
predict a real application's migration, throughput or storage costs.

## Managed replay

[managed.py](../../../../tests/fixtures/database_isolation/managed.py)
compares ten Lean schedules with the CLI. The parallel case uses
`run`, the others use `verify`. Changing the project file, hook or
seed independently must invalidate a saved plan before any hook runs.
Each call records its phase, working directory, worker root and mutant
identity. Fixture logs also record the run and handle. Hook output
stays private.

With the adapters at `d58f0b99`, SQLite matched all seven original
schedules, ten managed schedules and ten two-handle disposal cases
on macOS. The PostgreSQL 18.7 replay matched four original schedules,
managed serial, parallel and reset failure, and exit 75 alongside a
timeout during disposal. The comparison used a disposable Compose
project for each adapter. Both runs removed their containers and volumes.

For the two clean mutations, serial and parallel returned survived /
killed. Both started with the seed. The two-worker run used two creates,
one reset and two destroys. A timeout after commit produced timeout /
killed. Baseline exit 75 and baseline timeout exited 3 without starting
a mutant. Create failure, reset failure and hook timeout exited 2 without
a mutant test. Reset failure closed the announced candidate as `not_run`.
SIGINT during reset closed both selected IDs as `not_run` and exited
130 after destruction. Destroy failure retained both verdicts and
exited 2. Windows skips the Unix signal case.

### What each launch must leave behind

A baseline followed by a failed reset suffices to expose an adapter
defect. The expected calls contain one test, represented as a list
of four fields. Counting the bare string `test` in a list of such
records gave zero. The old loop skipped even the baseline receipt.
The same error affected the parallel diagnostic comparisons.

The [isolation proof](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentIsolation.lean)
projects any accepted pool history onto a worker. Its cell is initially
virtual. Successful creation certifies a seed and a successful reset
restores it. Each launch consumes one writer label. The probe commits
and writes a receipt before returning or sleeping. Updates to other
cells preserve the readback. The replay succeeds exactly when the
number of supplied labels matches the number of launches. It then
returns an initial zero and the writer's value for every label.
Destruction retires the cell for local reads, independently of external
cleanup success. This reasoning assumes real isolation and truthful
hooks. The stale timeout and aliased peer controls both fabricate a
kill for a surviving mutation.

The version 3 managed fixture lists 17 receipts across the ten schedules.
The ten paired cases exercise 30 more. The adapter discovers the files
independently, compares the exact names, reads each row and checks the
run, worker root, candidate, intended exit and committed values. It
matches the ordered test calls on each worker. The order in which it
reads different log files is immaterial. A missing file, extra label
or unaccounted launch invalidates the comparison.

### Candidate events and the final summary

The version 2 original fixture and the managed fixture share the
[report check](../../../../tests/fixtures/database_isolation/replay.py).
Candidate number and event sequence are distinct. In a real parallel
run candidate 2 announced itself at event 3 and candidate 1 at event 4.
Both probes wait for the peer before returning. Either announcement
order can precede either return order. A single worker handles the
selection in order. Diagnostics on stderr can leave gaps between
successive stdout event numbers.

The [notification model](../../../../formal/HoiminOracle/HoiminOracle/DatabaseIsolationReport.lean)
proves that the four parallel orders are exactly the two permutations
of starts followed by the two permutations of returns. It checks
archive acceptance with canonical increasing numbers and a prior
baseline when candidates exist. All allowed orders preserve the full
summary. [The adapter tests](../../../../tests/fixtures/database_isolation/test_managed.py)
exercise all 24 orders against each of the serial and parallel schedules.
They also change the identity, sequence, termination, output state,
receipt or summary independently.

[The managed projection](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentOutcomes.lean)
maps confirmed reusable exits to complete process outcomes. Its
`emission` theorem supplies the permutation required by
[`Scoring.reported`](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentScoring.lean)
given the delivered results and the scheduler's count of synthetic
closures. For arbitrary accepted histories each such closure adds
one `not_run` and one result to the total. A positive count rules
out a complete run. The exact score and the number of kills are
independent of these closures and of completion order. The scheduler
premise matters. One failed reset closes one announcement in this
fixture, whereas cancellation drains both selections.

Changing only the serial summary score from 0.5 to 1.0 passed the
previous comparison. It now fails. Every count and the exact score
are checked. For these two candidates the only positive denominators
are 1 and 2, both exact in the public floating-point representation.
Timeout / killed yields 1.0. With no conclusive results the score is null.
The timeout probe writes its intended exit zero before sleeping and
the corresponding event must carry `Timeout`. During teardown a
failure can still turn the run exit into 2 while the score remains 0.5.

The [joint Quint tests](../../../../formal/quint/managed_environment_test.qnt)
compare the pending candidate IDs with busy leases at observation
points where each worker has one assigned mutant. Completing the
peer's ID passes the two separate safety predicates. It fails their
joint comparison. A successful report before the required disposal
receipts fails the same check. These cuts assume confirmed shutdown.
The loss and retry models below cover missing receipts.

### Selection and first reservation

The audit separates the following observations. A fixture failure to read a
file or construct a workspace unexpectedly is an infrastructure error.

| Production decision | Lean representation | Observation and scope |
| --- | --- | --- |
| Exact inputs in resolver order, then the parsed project record | Ordered records keyed by normalized path | `internal-fixture` compares the first conflicting path, the error variant and all successful records. Digests stand for observed bytes. |
| Load the selected hooks | Parsed project record in the prepared inputs | `internal-fixture` distinguishes a changed project from a changed dependency. |
| Recheck live inputs and the initial workspace | Live records, selected entries and paths copied at start | `internal-fixture` varies the snapshot independently of the current files. |
| Publish the snapshot and verify the originals after creating workers | Two independent comparisons with the captured manifest | `internal-fixture` observes whether the workspace was published when the original changed. |
| Request the first managed lease | Selection gates and the registry reservation | `internal-fixture` checks the real shell, worker registry, hook calls and disposal receipt against the Quint histories. |

The model starts after path normalization and successful file reads.
It does not assume a filesystem snapshot across observations. An edit
restored before the next observation is invisible.

[Input resolution](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentInputs.lean)
succeeds exactly when all observations at each path agree. Successful
resolutions have equal output exactly when their sets of observations
are equal. The fixture interleaves the aliases of two paths and merges
the project parsed at the start after all five exact reads. Among 64
histories the first conflict was a seed read in 40, a project read in
16 and the final definition check in four. Four produced both sorted
records. Rust agreed in all cases.

[Preflight](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentPreflight.lean)
relates the parsed project to that ordered result. A selected name needs
a matching project when hooks load. At preflight the live records must
match, selected entries in the initial manifest must agree, and all
paths selected for copying at the start must be present. Restoring live
bytes cannot repair a stale copy. An excluded dependency still needs
to pass the live check.

The [workspace](../../../../crates/hoimin-cli/src/workspace/copy.rs)
compares the pending snapshot against the original tree before publishing
it. The [run machine](../../../../crates/hoimin-core/src/machine.rs)
requests another comparison after all workers have materialized and
before it dispatches the baseline. Both comparisons cover directories,
paths, file sizes and digests. A plain run can therefore fail with
`workspace.original.changed` even with no explicit fingerprint inputs.

For a named environment with successful lookup, a polled ticket and
successful unrelated setup, `first_from_observations` characterizes
reservation of an unused slot. The verification and live reads must
each yield the same set of path and digest pairs as the plan. Order and
multiplicity may differ. The project must match at reload, the selected
snapshot checks and both original comparisons must pass, and the
registry must still be open. `first_conflict` proves that no suffix of
a failed read sequence changes the first reported path.

The [Rust fixture](../../../../crates/hoimin-cli/src/fingerprint_inputs/tests/selection.rs)
uses the actual copy selection and manifest builder. Of 43 cases, one
failed at preparation, four at hook reload, 15 at live recheck and 11
at manifest validation. Twelve passed, including two without hooks.
A plain run skips environment lookup but still checks explicit inputs.
The fixture does not start processes.

The [selection model](../../../../formal/HoiminOracle/HoiminOracle/ManagedSelection.lean)
tracks a single handle. Every run copies the project, hook and seed,
each with two byte versions. Directory and size observations remain
fixed in this projection. A plain run has no explicit fingerprint inputs.
`admitted_originals` covers both comparisons for every selector.
`observed_clean` covers all observations before a managed reservation
for any finite history. A dependency can change at reload if restored
before capture. `closed_count` equates submissions for disposal with the
number of reservations in the command list, at most one and zero for
plain runs. Completion and retry belong to the disposal model.

[Lean replay](../../../../formal/HoiminOracle/HoiminOracle/ManagedSelectionITF.lean)
matched 159 transitions in four sampled and 14 directed Quint histories.
It requires a unique move for each complete row and the specified path
for each directed history. Fourteen corrupted rows check skipped or
spurious rejections, early reservation, incorrect disposal counts and
accidental provisioning. The guarded generator build took 5.08 s with
dependencies available and peaked at 774,096 KiB.

The [shell replay](../../../../crates/hoimin-cli/src/shell/tests/selection_trace.rs)
reads the same 18 histories. It applies the file versions visible at
each observation. It checks the stage of rejection, snapshot publication,
peak process tasks, retained leases and successful disposal. The conflict
case uses the resolver's per-read callback. All other cases start with
plan creation. Accepted plans go through saved-plan verification and
shell setup. The replay schedules cancellation during materialization
or just after the second original comparison. It does not prescribe
the order in which the supervisor joins output and process tasks.

| Observed result | Histories |
| --- | ---: |
| Unknown selector or conflicting exact reads | 2 |
| Rejected during saved-plan verification | 1 |
| Rejected at hook reload | 1 |
| Live or selected snapshot mismatch | 3 |
| Original mismatch before publication | 3 |
| Original mismatch after worker creation | 1 |
| Cancelled before reservation | 2 |
| Plain execution without a managed lease | 3 |
| Named execution with create, reset and destroy on the same ID | 2 |

The first plain counterexample restored a seed between capture and
validation. The fingerprint check passed, then publication failed.
Restoring the captured bytes before publication succeeds. Editing a
managed project after publication blocks the baseline at the second
comparison. These histories distinguish the two checks even though
they report the same diagnostic.

### Which registrations acquire a lease

The [routing proof](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentRouting.lean)
separates the worker reported on a process result from the destination of
a reservation. A plain test still reports its worker. Only a baseline
or mutant with a configured pool tries to reserve it. Probes and hooks
run directly even after sealing. No hook recursively creates a lease.

For any admitted selection, project the registered requests with a
destination onto the contention history. The assignment premise checks
the destination of each submitted ticket. Other activity still counts
toward shutdown. Given the first funded authorization and any worker in
range, `handoff` extends the same selection prefix for that worker.
The resulting history contains one reservation exactly when that worker
has a first issuer. This is also exactly when its ID belongs to the
destroy table, including after loss of the owner. `evidence` associates
each claimant with the selector's successful file observations.
The proof leaves changes between observations unconstrained.

Seven directed [Quint tests](../../../../formal/quint/environment_selection_test.qnt)
include a reset, a seal before claim and a peer still holding a lease.
Charging a peer's handle to an unused worker satisfies the single-handle
invariant in isolation. The comparison with the contention state rejects it.

The [44 generated cases](../../../../formal/HoiminOracle/corpus/environment-routing.jsonl)
start from the empty table or reach an in-progress create, reusable lease,
in-progress reset or quarantine. The [Rust replay](../../../../crates/hoimin-cli/src/process/environment/tests/disposal/contention/routing.rs)
observes 24 direct executions, two creates, two resets and 16 refusals.
Sixteen cases keep a separate registration alive at a hook barrier.
Each successful child records its environment ID once, or records its
absence. Refusal leaves no receipt. The replay checks the earlier lease,
the active count and the number of destroy children over two drains.
The probe supplies its own sentinel ID. The hook request is pre-bound
and routed through `register_run` just for this fixture. Normal hooks
enter `run_owned` directly.

### Sparse worker numbers and report order

The [sparse table](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentSparse.lean)
enumerates the first successful claimant of each worker and sorts
those tickets by worker number. Table construction uses at most one
row per ticket, even for the largest `u32` key. After a funded drain
the earlier interval model returns precisely the rows whose keys are
below its upper bound. It agrees with the whole table exactly when
every issuing ticket is in range. An unused or refused request does
not need to satisfy that bound.

In `undersized`, one request on worker 1 loses its task after reserving.
An upper bound of 1 gives a funded observation and no grant. The same
observation with bound 2 submits the pending destroy. The Rust registry
uses the allocated keys directly. Its size cannot serve as the upper
bound of the interval model.

[Handoff](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentSparseHandoff.lean)
relates each row to the selected test context and the destroy request
saved on first acquisition. It replays any accepted sequence of retries
and callback losses on the whole drained pool. Each worker outside the
table is unchanged. At settlement every row has one abstract destroy,
and the report is empty exactly when the pool is clean. Entries stay in
ascending worker order when successful rows drop out. Identifying a
deferred row by name alone in every reachable report is equivalent to
distinct names on the issuing tickets. One cutoff with an active peer
distinguishes two colliding names. This is a model premise about the
allocated names, independent of how UUIDs are generated.

Eight [Quint tests](../../../../formal/quint/environment_contention_test.qnt)
connect two allocated workers to the cleanup model. They retain the
labels of the original claims across a reset, callback loss and retry.
They check clipped, missing, duplicated or reversed keys, an overwritten
request, and the difference between a registered unpolled future and a
finished result still waiting for its caller.

The [six generated cases](../../../../formal/HoiminOracle/corpus/environment-sparse.jsonl)
register five requests on workers 0, 7, 65,537 and 4,294,967,295.
Every case gives the two requests on the largest worker opposite destroy
outcomes. [Rust](../../../../crates/hoimin-cli/src/process/environment/tests/disposal/sparse.rs)
polls the requests in the specified order and compares actual hook and
test receipts, retained effect IDs and the original output of
`Pool::errors` against the expected sequence. The first grant expires
for every key. The second starts four children. The final list contains
zero to four failures and persists through another drain. The fixture
uses the original ticket as a stable label for each observed UUID.

### Baseline admission

The [scheduler](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentSession.lean)
interprets a nonzero test exit in the context of the baseline or an
admitted mutant. The previous simulation excluded a failed or timed-out
baseline from random histories. The new schedules take both paths through
drain and destruction. In either case only worker zero runs. An injected
transition to testing without a baseline pass violates `Safety`.

For any pool size, `before_pass` excludes other workers and new kills
until the baseline succeeds. `failure_closes` and `finalization_only`
rule out subsequent create, reset and launch after either baseline
failure. `refines` maps accepted sessions to the pool history, including
the stop on failure. These are model proofs. The generator also checks
one serial interleaving of every CLI schedule against this relation.

Both new `strict` SQLite cases matched. The baseline commits to its
private database before exiting 75 or exceeding its two-second limit.
The CLI reports the corresponding termination, starts no mutant, destroys
the single handle and exits 3. The replay checks the hook log and both
mutant event kinds. See the [formal checks](#formal-checks) and
[CLI commands](#experiment-and-decision) for reproduction.

## Worker shutdown

All managed reservations must settle before the first destroy. A failed
create or reset still leaves a handle to destroy. The
[Lean pool](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentPool.lean)
tracks reservations independently of the slot map. For any fixed worker
count and any finite accepted history from the empty pool, `reachable`
proves the counter equals the number of workers creating, resetting,
ready or running. `drain_iff` requires a closed gate, no such workers and
both process and output evidence. `no_new_work` excludes later creates,
resets and launches. `projection` recovers the local history of each
worker. After drain, `destroy_iff_owed` permits destruction exactly when
that worker has more creates than destroys. Each count is at most one.

| Premise or observation | Model and evidence | Mode |
| --- | --- | --- |
| Arbitrary interleavings | `Pool.run` projects each worker through `ManagedEnvironment.step`. Process and output evidence are inputs. | model-only |
| Two-worker shutdown | The [ITF checker](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentITF.lean) requires exactly one of 30 commands to produce each complete Quint snapshot. A Quint drain supplies both certificates. | model-only |
| Failure during a peer reset | The [Rust fixture](../../../../crates/hoimin-cli/src/process/environment/tests/disposal.rs) seeds two dirty leases, holds reset 1 before spawn and fails reset 0. The first funded observation must defer both IDs. | internal-fixture |
| Hook calls, results and diagnostics | The [managed replay](#managed-replay) checks ten CLI runs and ten paired diagnostic cases on macOS with SQLite. | strict |

The fixture's first observation found zero destroy starts. After releasing
the barrier, reset 1 also failed. Both commands then started once. The
next report retained worker 1's exit 75 and worker 0's success. The
[generator](../../../../formal/HoiminOracle/HoiminOracle/Cli/EnvironmentDisposalAuditMain.lean)
uses the pool's decision before and after the barrier to drive the
disposal model. The fixture checks both reset diagnostics against their
lease names and checks both quarantines. The directed Quint history
`peerResetStep` and Lean replay retain the two failed preparations and
the subsequent destroy failure as three distinct errors.

The model's stop represents scheduler closure. Sealing the Rust registry
blocks new reservations. A process already admitted has its own start
gate and deadline. `Session.closed_results` proves that any accepted
suffix after scheduler closure preserves the baseline decision and
score. `Pool.closed_balance` counts one reservation released per late
result or reap. The `lateExitStep` history exercises a nonzero exit
after closure. Replay rejects a spurious kill, lost late completion,
and corrupted error counts. The timing of the scheduler decision
relative to process delivery is an input to these model-only checks.

The earliest conflict with an idle allocated handle follows a successful
baseline on worker 0. Reserve worker 1 and stop before its create finishes.
A check of worker 0 alone would authorize premature drain. The paired
control fails reset 0 with worker 1 running, leaving one active reservation
and two outstanding handles. Forcing the counter to zero authorizes drain
and violates the count invariant. The replay controls also reject early
drain, a repeated state and a missing error. These are deliberately
broken models. The [formal checks](#formal-checks) found no mismatch.
The pool abstracts away time, unmanaged work and actual OS counters.
The separate disposal model handles budget expiry and retries.

### Sealing during preparation

The registry closes under a lock shared by all handler clones. A
registered task that has yet to reserve its worker can still be refused.
An existing reservation can finish its hook and launch the test after
seal if both admission checks pass. Closing the process gate, cancelling
the token or reaching the run deadline before the second check can
prevent that launch.

The [admission proof](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentAdmission.lean)
uses `DispatchRegistration` and `AdmissionReads`. With monotone clock
samples for each call, `attempt_iff` characterizes a test attempt by
reservation availability, a confirmed hook, two live sets of spawn
checks and one shared deadline. `reusable_iff` also requires a confirmed,
non-cancelled test result. This describes the lease state. Sealing
still bars another reservation. The two drop lemmas distinguish an
unpolled registration from an owned task whose waiter left. These
model-only claims assume successful setup and valid process evidence.
They concern the final clock read before the OS call.

The [Rust fixture](../../../../crates/hoimin-cli/src/process/environment/tests/disposal/admission.rs)
matched [22 internal cases](../../../../formal/HoiminOracle/corpus/environment-admission.jsonl).
For both create and reset it seals before the first poll, at hook entry
or at test entry. It also drops the future before and after ownership
transfer. A barrier at each entry allows a token, gate or clock change.
A reset case uses different child commands for create and reset. The fixture
compares receipts in both working directories, failure codes, the lease
state and one final destroy per allocated ID. It checks that a detached
task retains its lifecycle guard and an unpolled drop releases it.
A missing child receipt on the successful path fails the fixture.

The seven directed Quint checks include a control that reuses stale
permission across the hook. Lean also checks that moving a signal to
the first call changes the result. A cold dependency build exceeded the
20 s guard. Building dependencies separately kept the same guard.
The incremental generator build took 5.56 s with peak sampled RSS of
810,528 KiB. See the [formal checks](#formal-checks) for reproduction.

### When a managed test leaves a reusable lease

| Premise and observation | Model | Evidence | Mode |
| --- | --- | --- | --- |
| Known test termination and output, with either supervisor failure flag | `combine` and the flags read by the handler | The process fixture supplies the receipt and flags to Rust. The CLI cannot inject them independently. | internal-fixture |
| A reservation and two admission calls | `Admission.decideRun` and the completion decision | Arbitrary monotone clock samples and process outcomes | model-only |
| A task registered before seal, or a waiter lost during a test | A dispatch ticket, a worker slot and independent supervisor counters | Internal entry barriers and shutdown observations | internal-fixture |
| Arbitrary interleavings of supervisor loads | `DrainAccounting.Walk` with dispatch stopped | The timing of individual loads is outside the CLI | model-only |

In [Pool.run](../../../../crates/hoimin-cli/src/process/environment.rs)
a hook needs exit zero. A test can exit 75 and still leave a lease
ready for reset. The [completion proof](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentCompletion.lean)
connects the two admission checks, hook receipt and test output to
`Admission.after`. Once reserved, a worker needs a successful hook,
both permissions, complete test output, both supervisor checks and
a non-cancelled result to become reusable. This says nothing about
whether the scheduler requests another run. With no prior spool error
all three output tasks must complete. On pipe timeout, the baseline
has an output error. A mutant retains its termination at the process
boundary and fails the managed check with `environment.drain`.

The [handler](../../../../crates/hoimin-cli/src/process/mod.rs) reads
the reap failure flag before the output failure flag. The test's own
registration is still live. Requiring an idle supervisor here would
reject a complete test even with a single queued guard. A peer can
publish a reap failure between the two reads. In the shortest model
witness, one failed reap moves a spawned peer to the joined state.
The first check can succeed and a fresh check must fail. A join
failure between those same reads affects the first check. Lean proves
the exact condition for any observed prefix and intervening events.
The model assumes ordered observations of sticky flags. It does not
prove a memory ordering guarantee for concurrent atomic loads.
Quint detects both swapping the loads and reusing the first observation.

For [36 receipts](../../../../formal/HoiminOracle/corpus/environment-completion.jsonl)
the [adapter](../../../../crates/hoimin-cli/src/process/environment/tests/disposal/completion.rs)
checks both origins, six terminations and three output classes against
all four pairs of failure flags. It exercises the production output
combiner and confirmation predicate on 144 inputs. In 24 of these
cases the adapter also runs a real hook and test, checks the return
value, lease and destroy calls, and tries to reuse quarantined leases.
The child exits zero, exits 75 or receives cancellation after recording
its ID. A confirmed cancellation prevents reuse but still allows
destruction. Either injected supervisor failure blocks both. These
cases hold the flags fixed. Only the models insert a failure between
loads. The guarded proof build took 2.88 s at 729,712 KiB peak sampled
RSS. All seven results use only standard Lean axioms.

### Reservations after a supervisor failure

The failure flags belong to the handler. A later claim inspects the
seal and lease state only. Even after a peer loses evidence, an open
worker can still start a create or reset and then run a test. A fresh
completion check prevents reuse. The shell's decision to dispatch
further work is a separate question.

The [monitor](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentSticky.lean)
keeps the two observations for each reservation. It projects onto the
ordinary contention history, allowing early failures without requiring
a successful hook. When a failure becomes visible, fill in any missing
reads with the current bits. For each worker, at most one old holder
can still publish a reusable result. With complete non-cancelled output
and no further failure, `finish_now` characterizes exactly when this
can happen. A reap failure after the first load can go unseen. A join
failure before the second load cannot.

For any finite suffix after either failure, `per_worker` bounds new
successful claims by one per worker. The bound counts neither an old
holder's publication nor refused claims. Distinct ticket identities
and the unique final holder or retirement give the bound even when
old waiters are still present. A witness attains both limits on the
same worker. The old holder publishes success, a subsequent reset ends
in quarantine, and the third claim fails. The same sticky evidence
prevents a later grant for destruction under the ordered drain loads.

The [Quint projection](../../../../formal/quint/environment_sticky.qnt)
uses complete non-cancelled receipts and one occurrence of each possible
failure. [Lean](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentStickyBound.lean)
proves its exact upper bound of `8k + 3` steps for any assignment of
`k` tickets. Each ticket adds at most two reads to the earlier bound.
Reaching the limit requires every ticket to receive a grant, complete
both reads and finish without a waiter. The registry must be sealed
and both failures recorded. These conditions also suffice.

All 11 tests passed. Among 5,000 sampled histories, 138 crossed a reap
failure with a prior successful read and one had two late successes.
All settled. Directed histories reached both limits on one worker and
the full 35 steps for four tickets. Using stale output violated Safety.
The [replay](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentStickyITF.lean)
matched all 280 transitions in ten histories and rejected six altered
rows, including a lost failure and a stale read.

The [Rust replay](../../../../crates/hoimin-cli/src/process/environment/tests/disposal/contention/sticky.rs)
drops a peer completion guard without confirming it. Four directed
schedules run at each of two barriers, before the hook or before the
test. Both children exit zero. The replay checks the actual handle,
the calls on each worker, `environment.drain`, later refusals and
deferred disposal over two funded drains. With zero budget, an idle
observation still preserves each bit separately. A busy observation
masks both. The two schedules interleaving changes within synchronous
loads remain model-only. No real child is abandoned.

### Resource limits, reuse and scoring

The [classifier](../../../../crates/hoimin-core/src/report.rs) distinguishes
memory exhaustion and a process limit from an ordinary nonzero exit.
The earlier scheduler model could represent neither limit. A baseline
that hits either limit closes admission. A confirmed mutant result
leaves a lease requiring reset. A late result still releases the active
reservation but cannot affect the recorded score.

The [scoring proof](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentScoring.lean)
maps each reusable completion to a pool event and checks that it leaves
the running slot dirty. For any accepted session history, the increase
in kills equals the killed count in the summary of delivered mutant
results before stop. Timeout and both resource limits leave the exact
score unchanged and set the incomplete flag. Infrastructure failures,
cancellation and remaining selections have separate finalization rules.

Quint retains the three distinct causes until the worker resets or
starts disposal. The Lean trace reader checks the cause using the last
event for each worker. It rejects a kill credited to a failed baseline
or an incorrectly passed baseline at drain. The mixed schedule covers
two consecutive limits followed by an ordinary kill. These are model-only
checks. The completion fixture injects both limit terminations at the
process boundary. The tests do not require an OS to exhaust resources.
The guarded proof build took 3.32 s at 744,464 KiB peak sampled RSS.

### Repeated reservations of one handle

A count of successful tests alone cannot justify a reset. One return
followed by two reset requests would reuse the same permission twice.
The [history proof](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentReuse.lean)
projects an arbitrary list of completed requests onto the local lease
machine. A dropped unpolled request and a refused reservation contribute
no events. Hook failure retires the lease during preparation. A denied
test entry retires it before launch. A child that ran but supplied no
usable result retires it from the running state. Once retired, any
number of requests leave the lease unchanged.

Erase everything except reusable returns and resets. For every worker
in an accepted pool history the remaining list consists of return/reset
pairs followed by at most one unpaired return. Before destruction that
last return exists exactly when the lease needs reset. Destruction may
consume the handle without using that last opportunity. The local
projection assumes completed calls in reservation order and interprets
a test attempt as reaching the child. It does not infer the scheduler's
order from a registry seal.

Quint runs 16 resets on one handle, alternating a nonzero exit and a
timeout. It also rejects a second reset and a request after retirement.
The Lean generator replays each of the 22 admission rows and checks
its projected history and final slot. For all 11 reset cases the
[Rust replay](../../../../crates/hoimin-cli/src/process/environment/tests/disposal/admission.rs)
runs a real create and baseline first. Separate child commands record
the original ID in both directories. The fixture checks the ID again
after reset or refusal and counts the final destroy. The guarded proof
build took 3.28 s with peak sampled RSS of 754,992 KiB. The six public
results use only standard Lean axioms.

### Competing reservations and unread results

Register A, then B for the same worker. Poll B first and let it reserve
the worker. Dropping B's waiter now leaves two live registrations. A
must receive `environment.unavailable` if it attempts to reserve before
B publishes the result. Once B publishes a reusable result a new caller
can reset the same handle. It need not wait for B's guard to drop or its
caller to collect the result.

The [registry model](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentContention.lean)
distinguishes these events for any finite number of tickets and any
assignment to worker numbers. It models ordinary task returns, including
failed hooks, refused spawns, cancellations and detached waiters. It
assumes the task publishes its result before releasing its guard once it
has acquired a lease. An unpolled future can release its guard directly.

- [Reservation order](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentOrder.lean)
  proves that each worker's successful claims, in order, are exactly the
  publishing ticket IDs followed by its current holder, if any.
- [Serialization](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentSerialization.lean)
  recovers the reuse history for every assignment of admission and
  completion evidence matching those publications. It includes the
  outstanding create or reset and proves the return/reset alternation.
- [Registration](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentRegistration.lean)
  maps the same execution onto dispatch tickets. The projection counts
  outer guards. [Coverage](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentCoverage.lean)
  derives a distinct ticket for each busy worker and permits additional
  process, output and destructor evidence.
- [Sealed histories](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentSealed.lean)
  keep the allocated set fixed even when an owner completes between
  supervisor loads. With dispatch stopped, the first lifecycle reading
  still governs the poll. A later clean reading cannot retroactively
  authorize the batch.

[Quint](../../../../formal/quint/environment_contention.qnt) uses three
tickets for one worker and a fourth for its peer. Among 5,000 traces,
582 reached detached ownership, 85 had both workers held, 26 overlapped
a reset with the previous guard and five started a reset with an unread
result. All 30 directed tests passed. Releasing a guard on waiter drop
violated the count at step five. The [Lean reader](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentContentionITF.lean)
matched eight traces and 172 transitions. It rejected six single-row
corruptions. The guarded generator build took 5.07 s at 1,337,728 KiB
peak sampled RSS. The public proofs use only standard Lean axioms.

The [Rust fixture](../../../../crates/hoimin-cli/src/process/environment/tests/disposal/contention.rs)
replays all four directed traces twice, at hook and test entry. It maps
the workers to 0 and 65,537, checks effect IDs and errors, reads real
child receipts and verifies one destroy per handle across two shutdowns.
Three schedules use `register_run`. Publication and release can occur in
the same poll, so these schedules observe their combined effect. The
fourth uses `Pool::run` and the activity guard inside a test-owned task
with barriers before claim and after publication. A cancellation at the
start gate can leave the resource supervisor's guard live while a blocking
thread destroys it. At the publication barrier the fixture keeps the task
guards in place and waits for that extra guard to drop before comparing
the count with the trace. The eight cases passed 20 repeated runs. These
private interleavings do not imply that the CLI scheduler submits
conflicting tests for a worker.

### Shutdown during supervisor destruction

Both workers have created an environment. Cancel one test at its
start gate, drop its waiter and let the other test finish. When the
cancelled request returns, the pool has one quarantined handle and
one dirty handle. Both still require destruction. The request count
is zero, but the lifecycle count stays at one until the blocking
thread drops the supervisor.

The [Quint model](../../../../formal/quint/environment_supervisor.qnt)
separates sealing the registry, reading the lifecycle count and deciding
whether to submit cleanup. With both recovery flags intact, the first
iteration has four outcomes.

| Supervisor released | Time at decision | First iteration | Destroy starts at that point |
| --- | --- | --- | --- |
| Before the read | Expired | Both flags true, both commands deferred | 0 |
| After the read | Expired | Both flags false, both commands deferred | 0 |
| Before the read | Remaining | Register both commands | 0 until spawn |
| After the read | Remaining | Wait for another iteration of the same call | 0 |

The [saved counterexample](../../../../formal/quint/counterexamples/environment_supervisor_requestsOnlyStep.itf.json)
is a defect in a deliberately weakened model (`model-only`). After
`Cancel → Detach → Return → Peer → Seal → Read`, the first sample is
one. At step seven, `Funded` consults only requests and registers two
commands. The count jumps to three. The correct decision is `Retry`.
Each of the first six events is required to reach this decision point
from the two held requests. The [Lean reader](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentSupervisorITF.lean)
reconstructs the bad decision and checks that ordinary replay rejects
it. The negative controls also cover resampling, lost evidence and
duplicate starts. No early release was observed in Rust.

The [Lean proofs](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentSupervisor.lean)
reuse dispatch registration, sealed-pool coverage, cleanup admission
and the batch launch count. They apply to arbitrary finite ticket
lists and worker bounds.

- `cancelled` and `registration_counts` follow the cancelled task.
  With one peer still active, the count goes from two to three at
  preparation, back to two on early return and down to one when the
  supervisor is released if the peer is still present. `split_owner`
  and `count` relate this to the request projection. `busy` rules out
  authorization on a positive first read regardless of later loads.
  `release_window` constructs the legal release between loads.
- `two_workers` starts from an empty pool and uses the same commands
  as the trace reader. The peer can finish before detachment, between
  detachment and return, or after return. Each order leaves two handles
  and one registration. Releasing it after the read defers both commands.
  A fresh read with time left admits a successful continuation for both.
- `grant_iff` requires stopped dispatch, a sealed reachable pool and
  ordered reads. A fresh grant needs remaining time, zero request and
  supervisor activity, intact child reap and output join evidence and
  at least one allocated worker. `loss_blocks_retry` rules out authorization
  after any finite registration history that started with a failure or
  recorded one along the way. `released_poll` gives the exact two bits
  on a fresh idle read, even at expiry. `launch_iff` also requires successful
  setup and OS spawn, with a monotone clock still before the deadline
  at the final check. It identifies the unique batch entry for a worker.
- `receipts` counts actual launch commands across arbitrary retries.
  Deferred and registered commands have zero starts. A successful
  receipt implies one start and zero further starts for that ID.
  `completion_iff` gives one possible successful continuation for all
  handles together, within nine batch events per handle in total.
  This bound measures model events, not elapsed time.

The [Rust replay](../../../../crates/hoimin-cli/src/process/environment/tests/disposal/contention/supervisor.rs)
uses `register_run` on workers 0 and 65,537. It blocks only the
cancelled test's [destructor](../../../../crates/hoimin-cli/src/process/blocking.rs)
and waits for its release acknowledgement. Holding `shutdown_owner`
lets the real `drain_for_shutdown` seal the pool before the first
load. A second barrier records the value from that load and allows
release before the remaining loads. Each poll also records whether it reached
the evidence check and which flags it returned. Polling the future
once on a single-thread runtime makes both cleanup registrations
visible before either child can run. The test advances Tokio's clock
to force expiry. The outer timeout only detects a missing barrier.

Eight directed histories cross the two waiter/peer orders with the
four rows above. Three more release the supervisor between polls with
and without time left, or retain it across an expired call into the
next call. Five cover a still-held supervisor, expiry after registration
but before spawn, and loss of reap, output or both.
Evidence loss uses unconfirmed completion guards. The fixture checks
the live count, seal, lease states, drain reports, pending commands and
child receipts by opaque ID, including repeated calls. All 20 histories
matched on macOS in 20 consecutive runs. These are `internal-fixture`
observations. A missed barrier or failed child setup is an
`infrastructure-error`.

The scheduler must stop new dispatch and keep the runtime alive.
Successful progress assumes the blocking thread runs, both child
commands can start and exit successfully, their output is collected,
and sufficient budget is available. The proof gives no OS scheduling
guarantee. The replay uses the portable backend and distinct handles,
coalesces preparation and early return within a poll, and drives the
two cleanup commands to the same outcome. It does not explore arbitrary
kernel interleavings or prove the Rust implementation.

With seed 1172, 5,000 sampled runs of up to 18 transitions reached a
live owner at sealing 2,230 times and a release after the read 555
times. The model allows up to three reports per trace. The 13 events
exclude initialization. Sampling found no safety violation. The
guarded Lean builds and checks ran serially within 20 seconds and
2 GiB each. All sixteen public theorems use only standard Lean axioms.
The [formal checks](#formal-checks) below include the model. To replay
just the implementation, run
`cargo test --locked -p hoimin-cli --lib detached_supervisor_matches_quint_and_lean`.

The [replay index](../../../../formal/quint/traces/environment_supervisor.json)
lists the expected files and step limits for samples and fixed schedules.
This fixture drives both groups. The [formal checks](#formal-checks)
describe how the other fixtures select schedules.

### Which request supplies destroy

Registration order does not decide which context survives. In the
[claim proof](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentClaims.lean)
a ticket contributes at most one successful claim. A refusal, a dropped
unpolled request and a lost queued task contribute none. Every allocated
worker in an authorized destroy batch has exactly one first claimant,
including after an interrupted reservation.

The [binding proof](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentBinding.lean)
uses that first claim for the saved destroy command. A reset keeps the
handle but reads the current effect, worker directory, run and resource
limits. Each destroy attempt refreshes admission and keeps the original
payload. Distinct handles for different workers assume distinct draws.
The proof treats ASCII case classification as input. Writing identity
after binding would remove the handle, and replacing one request with
another must clear stale aliases while preserving unrelated names.

The [Quint tests](../../../../formal/quint/environment_contention_test.qnt)
include a control that overwrites the saved command on reset. The ordinary
ownership invariant still holds, but the original issuer check fails.
The [six Lean rows](../../../../formal/HoiminOracle/corpus/environment-binding.jsonl)
vary the polling order of one baseline and two mutants registered in a
fixed order. They deliberately vary the run and directory for a single
worker in a private pool. This probes the source of each field. Normal
CLI dispatch need not vary either field.

The [Rust fixture](../../../../crates/hoimin-cli/src/process/environment/tests/disposal/binding.rs)
starts a private driver with stale canonical and mixed-case names. Each
case observes the real ID, working directory, worker, run, mutant and an
unrelated name on seven child processes. It checks the saved effect and
limits after each reservation, cancels the first request's token and
gate and forces a pre-spawn cutoff. The new cleanup deadline and fresh
admission survive inspection. Two subsequent shutdown calls run destroy
once in total. All six cases passed 12 consecutive replays.

### When the owned task itself is lost

A count of zero lifecycle guards does not imply that every raw
`Reserved` marker has been cleared. Register a request, poll it, reserve
the worker and then stop the runtime hosting the owned task before the
hook starts. The guard drops without a write to the registry. The waiter
gets `process.lifecycle.join`. A later request for that worker gets
`environment.unavailable`. The pending destroy command still belongs to
the original handle.

The same join error before reservation has a different effect. A worker
without a handle still owes no destroy. An existing handle retains its
permission to reset. This distinction is independent of whether anyone
is still waiting to collect the error.

The [interruption proof](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentInterruption.lean)
shows that the four operations above form a shortest history leaving a
reservation without an owner. It preserves the raw marker and projects
the lost publication onto retirement and guard release. This projection
preserves the result of every reservation attempt and membership in
the first authorized destroy table. The [readback proof](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentReadback.lean)
reconstructs this effective state from the tickets. A refusal and an
unstarted task contribute no new permission. At most one ticket can
retire each worker.

The [Quint model](../../../../formal/quint/environment_interruption.qnt)
passed 14 tests. With interruption permitted immediately after the first
poll, 21,640 of 25,000 traces contained an unstarted call, 1,262 lost
a reservation owner and 31 lost both owners. None interrupted a reset.
Restricting the fault to reservation holders reached seven interrupted
resets in 5,000 traces.
A directed test also covers this path. Returning the handle to the dirty
state on task loss violated safety. Lean replayed nine traces and 156
transitions and rejected five corrupted rows. The guarded generator
build took 7.37 s with 854,080 KiB peak sampled RSS.

The [Rust fixture](../../../../crates/hoimin-cli/src/process/environment/tests/disposal/contention/interruption.rs)
runs the affected request on a separate current-thread runtime. It
retains the handler and any peer on the control runtime. The five
directed histories cover an empty worker, a pending reset, a create and
a reset in progress, and a peer lost after seal. Two barrier settings
and three evidence settings give 30 cases. A missing reap or output
confirmation leaves every destroy deferred across both shutdown calls.
With intact evidence every allocated ID has one destroy receipt.
All cases passed 12 repetitions. No child was running on the runtime
that was stopped. This injection exercises task cancellation inside
the test harness. It makes no claim about a CLI crash, poisoned locks,
OS child recovery or external writers.

### How long competing calls can remain active

For `k` tickets, at most `6k + 1` operations change the model. Each
ticket can submit, poll, claim, publish, release and leave. The registry
can seal once. This counts the request protocol. Process waits, repeated
shutdown polls and the disposal protocol can still take arbitrarily long.

The [length proof](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentBound.lean)
accounts for every prefix. Discarding an unpolled future saves four
operations, losing a queued task saves two, and a refused claim saves one.
Losing a reservation owner combines retirement and release. The number
of workers with a lost owner measures exactly how many such combinations
occurred. For every worker assignment a serial successful schedule can
attain the bound. Maximum length requires all results to have been read
or detached and every request to have published, with no lost owner.

The [quiescence proof](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentQuiescence.lean)
distinguishes a terminal exploration from zero activity. An explorer
with no enabled move has sealed, used all its tickets and cleared every
waiter. A supervisor can start cleanup with unread results and unused
tickets, provided dispatch has stopped. The shortest ordinary continuation
from a sealed pool has the following additive cost.

| Current request | Operations to zero guards |
| --- | --- |
| Unpolled | 1 to discard |
| Queued | 2 to refuse the claim and release |
| Holding | 2 to publish the outcome and release |
| Returning | 1 to release |
| Free, discarded or finished | 0 |

This is between one and two operations per active registration. The
proof constructs a continuation for arbitrary owner results, even
after earlier task losses. It rules out shorter ordinary paths. Another
task loss can skip part of that work. The proof assumes tasks can make
the chosen moves and makes no prediction about elapsed time or fairness.

Both four-ticket models now sample up to 25 transitions. All 35,000
sampled histories reached a terminal state. None of the 5,000 ordinary
samples used all 25 transitions. The directed `gapStep` does, and a
further move fails. A control that advances only the index passes the
registry invariant and fails the length check. Another directed run
reaches zero guards in six moves with one ticket in each active phase,
before collecting any of the three task results.

### From supervisor registration to the first destroy batch

A completed baseline can leave one handle needing reset. Register a
second request and keep it unpolled. The pool now has no busy worker,
yet the supervisor has a live registration. Counting only reservations
would allow destruction too early.

The [drain proof](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentDrain.lean)
uses the [dispatch proof](../../../../formal/HoiminOracle/HoiminOracle/DispatchRegistrationProofs.lean)
for the intervals between the five loads of one shutdown poll.
Dispatch must have stopped without an outstanding insertion grant.
Each busy worker must be covered by a distinct owned lifecycle.
The model allows additional tickets, including an unpolled future,
an owned task whose waiter left and a supervisor still being destroyed.

For any reachable, closed pool under these assumptions the first batch
can be submitted exactly when three conditions hold.

1. The authorization clock still reads strictly before the deadline.
2. At the first load every ticket is idle with both confirmations intact.
3. At least one worker has acquired a handle.

Lean derives the pool's quiet condition from registration coverage and
proves the first table contains exactly the acquired workers. A later
poll can stop seeing a pending task. It cannot repair a recorded failure.
These are model-only properties. The model starts with the owner lock
held and leaves OS scheduling and the implementation of the atomic
loads outside the proof.

The [admission fixture](../../../../crates/hoimin-cli/src/process/environment/tests/disposal/admission.rs)
checks both an empty pool and a completed baseline. The owner first
waits with budget remaining. The fixture drops the unpolled task after
the next lifecycle read and advances the clock to the deadline. Each
row of `polls` in schema 2 records the reap and output flags and
whether the registry shows a submission. The expired iteration returns
both flags false. A fresh zero-budget call returns both true and still
leaves any command pending. Only the final funded call submits, and
only in the baseline case. Quint detects a control that uses the later
task count for the earlier observation. The guarded proof build took
2.65 s at 731,504 KiB peak sampled RSS. All seven results use only
standard Lean axioms.

### Why the order of the loads matters

The [sampling proof](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentSampling.lean)
allows arbitrary task losses and publications between consecutive loads.
Once the first lifecycle count is zero it stays zero if no new ticket
can be submitted. When the last owner disappears just after a positive
count, only a fresh poll can grant cleanup, even with the same funded
deadline. Extra tickets can still block the grant through failed process
or output evidence.

In the opposite direction, seal alone cannot stop a new registration.
A deliberately late submission just after a zero count can leave cleanup
registered alongside an unpolled call. Polling that call still yields
`environment.unavailable`. This is a counterexample to dropping the
stopped-dispatch premise. The [private handler tests](../../../../crates/hoimin-cli/src/process/environment/tests/disposal/contention/interruption.rs)
reproduce both orders, at hook and test entry, and inspect registration
before releasing the destroy command. All four combinations passed 20
repetitions and produced one receipt per handle across both final drains.

The [dispatch proof](../../../../formal/HoiminOracle/HoiminOracle/ManagedEnvironmentDispatch.lean)
aligns cancellation-gate insertions and supervisor submissions by ordered
effect ID. Given matching cumulative logs at both endpoints, a stopped
gate excludes submissions in all four gaps. Publishing cancellation is
sufficient. Recording its timestamp still allows an outstanding dispatch
grant to be spent. A scheduler may also stop without cancellation if it
has no held grant and offers no further work.

The shell calls `register_run` under the dispatch lock before spawning
the wrapper. Its [audit](../../../../crates/hoimin-cli/src/shell/tests/shell_drain.rs)
compares the ordered effect IDs when draining, including registrations
that were subsequently dropped. Swapping two IDs with the same count
trips the audit. The [cancellation replay](../../../../crates/hoimin-cli/src/shell/tests/cancellation_gate/pool.rs)
also checks this sequence at each checkpoint of 902 two-request and 16
four-request histories. The latter also run with delayed output joins.
These tests exercise the dispatch boundary separately from the private
pool injection. The lock and atomic operations remain implementation
assumptions in Lean.

### From reservations to disposal

The [Lean handoff](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentHandoff.lean)
builds a list of eligible worker numbers at the first drained snapshot.
`coverage` and `unique` give each outstanding worker exactly one batch
index. An empty list admits no submission. With a funded owner and
the two certificates, `funded_iff` and `registers_all` cover the first
submission. The batch retains its indices across retries.

For every accepted batch prefix, `refinement` projects the commands
for each index onto the drained worker's transition relation. A cutoff
leaves the destroy available. Launch commits the destroy. A permanent
rejection commits it and records failure with zero launches. A missing
receipt also records failure. Once there are no pending, registered or
running commands, `settlement` proves exactly one abstract destroy per
index, one more registration than cutoffs and a successful final state
exactly when the issue is absent. This is a conditional result. A caller
can keep running out of time before spawn.

Quint's `transferTest` starts with one late test exit and a failed reset.
It follows both workers through cutoff, rejection and successful retry.
The controls reject a busy pool, a second unallocated ID in a two-ID
batch and premature consumption of the deferred destroy. These checks
and the Lean results are model-only. The guarded handoff build took
3.73 s with peak sampled RSS of 709,440 KiB.

The internal `peer_reset` schedules use workers 0 and 1, then 1 and 7.
The sparse pair reverses the two child outcomes. Both runs check the
registry keys, hook IDs, worker directories, deferred observations,
child starts and repeated reports. The Lean generator rejects swapped
or duplicated worker numbers. The fixture seeds dirty leases directly.
The scheduler's choice of workers is outside this comparison.

### Replaying all worker IDs together

An empty list of eligible IDs cannot certify completion. Start with one
worker, fail its create hook and drain the pool. A single destroy moves
it from retired to destroying and clears the eligible list. Removal and
receipt loss both leave that list empty. The model-only search tried
the empty suffix, then all three single events and all nine ordered
pairs of destroy, removal and leak. One single event and two pairs were
accepted. The guarded runs took 3.11 s and 0.47 s, peaking at 648,016
and 213,920 KiB. The generator retains the three distinct observations
in `poolReplayControls`. This is a counterexample to rebuilding the
batch from eligibility. The Rust registry retains the submitted IDs.

The [global replay](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentPoolReplay.lean)
keeps the first index table. It translates interleaved events to one
accepted pool history in the original order. It preserves every worker
outside that table. The [lifecycle theorem](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentPoolSettlement.lean)
starts with an arbitrary reachable prefix and an accepted drain, then
handles every accepted retry history, including evidence loss. For
every configured worker, being unused, done or leaked is equivalent
collectively to settlement. All allocated IDs are done exactly when
the current registry has no issues. The argument covers empty pools,
gaps in the numbering and registered children with no waiter.

| Observation | Correspondence | Mode |
| --- | --- | --- |
| IDs 1 and 7 with different outcomes | The generator checks one ordered pool replay, each local projection and the unchanged unused IDs against the same Rust fixture rows. | internal-fixture |
| Waiter expiry with both children running | Quint compares the pooled and individual results through loss of a receipt and through two successful removals. | model-only |
| Swapped or duplicate IDs, premature destroy, lost rejection | Controls reject a misdirected publication, a command consumed at cutoff and an omitted final rejection. | model-only |

The guarded replay and settlement builds took 0.68 s and 1.35 s,
peaking at 690,304 and 709,088 KiB. The axiom audit reported only
`propext`, `Classical.choice` and `Quot.sound`.

### Unused workers and scheduler results

The earlier Quint `settled` predicate required a disposal result from
every configured worker. The shortest counterexample is `init → stop →
drain`. Both slots remain unused, so there are no commands to submit.
A second witness uses only worker zero and publishes a failure. Both
regressions failed before correcting the predicate. This was a model
defect. The Rust registry contains only acquired leases.

The [scheduler proof](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentSessionHandoff.lean)
establishes that a session without a passed baseline has zero kills
and no reservation outside worker zero. Once the scheduler has closed,
every accepted pool continuation also runs in the reachable session,
preserving the baseline decision and kill count. The reachability
condition matters. A fabricated peer reservation before baseline pass
could let the pool release a worker that the session cannot address.
`shutdown` applies this result to an entire retry history.

For all ten managed schedules, the Lean generator reconstructs the
batch from the drained worker table, executes it and compares its
translated commands with the original per-worker fixture. It checks
score preservation, accepts an empty schedule and rejects missing
publication, duplicate destroy and early peer work. The replay of
batch commands is model-only. Only hook observations, statuses and
exit codes are part of the strict public comparison. The guarded proof
build took 3.11 s at 710,624 KiB peak sampled RSS.

The macOS SQLite replay matched all ten managed schedules and ten
paired disposal cases. The host had less than the default 10 GiB of
free space. The local replay added `--min-free-space 8GiB` to the
fixture's `plan` and `run` commands. The normal [managed replay](#managed-replay)
uses the default. The local command changed no expectations.

```sh
.venv/bin/python - <<'PY'
import sys
from pathlib import Path
sys.path.insert(0, "tests/fixtures/database_isolation")
import managed, replay
original = replay.invocation
def local_invocation(*args, **kwargs):
    cmd = original(*args, **kwargs)
    return cmd[:2] + ["--min-free-space", "8GiB"] + cmd[2:]
managed.invocation = replay.invocation = local_invocation
managed.run(Path("target/debug/hoimin").resolve())
PY
```

### Conditions for shutdown to finish

For a valid closed pool with `a` active reservations, `Pool.drain_path`
constructs a path of exactly `a + 1` commands. It reaps each remaining
reservation and supplies the two drain certificates. This path requires
actual reaping and output evidence before the final step.

The [Lean progress proof](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentProgress.lean)
starts from any sealed registry with both certificates. Count three
remaining steps per pending command, two per registered child and one
per running child. Submission, launch and result publication each
strictly decrease the sum. Renewing a grant may require two more steps
to release and reacquire the lock. `settle` constructs a continuation
within three times the sum, assuming available funding, successful
launches and publication of the supplied outcomes. From a fresh batch
of `n` commands, `bounded` gives a conservative limit of `9 * n` steps
for that continuation. A published failure also settles a command.

There is no upper bound on all schedules. `repeated_cutoff` proves that
any number of submissions can return a single-worker registry to its
original pending state. Quint exercises six rounds with two workers,
then checks every decrease through success and failure. A second test
starts with a detached waiter, a live child and a deferred peer. These
are model-only checks. They give no wall-clock bound or guarantee of
funding, process reaping or publication. The guarded incremental proof
build took 2.88 s and peaked at 698,960 KiB sampled RSS.

### A bound for every accepted prefix

The [retry bounds](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentRetryBounds.lean)
count each batch submission once, even when it registers several IDs.
For any initial registry of `n` IDs, let `C` bound the number of
individual pre-spawn cutoffs. Let `I` bound all lock, certification,
observation, polling and waiter timeout steps. For every accepted
prefix within those budgets, `settled_by` proves that reaching
`2 * n + 1 + 2 * C + I` commands implies settlement. Losing supervisor
evidence is an external event. Apply the bound to the batch commands
after erasing those markers with `Retry.refines`.

The proof separates two counts.

* Each owed or registered ID still needs two local steps, launch and
  publication. A running ID needs one. Pre-spawn rejection completes
  both in one step. The final work plus local steps plus rejections
  equals the initial work. Zero work means no pending or busy IDs.
* A single bit records whether any ID is pending. Submitting the batch
  clears it, and only a cutoff can restore it. There are at most
  `1 + C` submissions. After loss, `after_loss` rules out the extra
  submission cost for every later cutoff.

For two IDs, `singleCutoffBoundTest` reaches the bound with one cutoff,
six overhead steps and seven other commands. The final two reports
record a missing receipt and a failure. Settlement says nothing about
successful removal. A history stuck polling with lost evidence can
exhaust the overhead budget and remain pending indefinitely.

Quint checks both counts at each step. Three controls corrupt the grant
count, count a waiter timeout as a cutoff or charge an extra step for
rejection. Lean replays the counters from the commands in each ITF
history and detects extra grants and local steps. The guarded proof
build took 3.53 s at 713,888 KiB peak sampled RSS. The axiom audit of
all six public theorems reported only `propext`, `Classical.choice`
and `Quot.sound`. These are model-only checks.

### Infinite shutdown histories

The [liveness theorem](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentLiveness.lean)
removes any fixed bound on polling or time between attempts. An execution
supplies a state and an accepted retry event at each natural-numbered
step. For any fixed pool size, `reaches_iff` proves that such a history
reaches settlement exactly when both conditions hold.

1. At every unfinished state some future step changes at least one
   worker's disposal phase. The very next step may qualify.
2. There is a point after which no pre-spawn cutoff occurs.

A change can be a cutoff. A lock handoff, poll, lost certificate or
owner timeout alone cannot qualify. `changes_iff` proves this distinction
against the actual slot function. After the last cutoff, each change
strictly decreases local work plus the pending bit. The sum reaches a
minimum, after which every slot is constant. If any work remains at
that point, condition 1 fails. Settlement, once reached, persists.

Lean constructs independent counterexamples. A funded owner can poll
the same pending command forever. Alternatively the owner can submit,
expire, leave and reacquire forever. The first execution satisfies only
condition 2 and the second only condition 1. Neither execution requires
loss of supervisor evidence. The polling loop omits observer counters
that cannot affect the next decision.

Quint checks a finite delay of 32 polls before submission, during work
and after settlement. It also checks 16 changes of owner after evidence
loss and six repeated expiry cycles. The infinite result is model-only.
It imposes no scheduling guarantee on the OS. The guarded build including
the progress dependency took 4.66 s at 697,680 KiB peak sampled RSS.
The seven public results use only standard Lean axioms.

### Which infinite histories have a stable report

[The extension for lost callbacks](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentOrphanLiveness.lean)
observes the full ordered list of names and issues at *every* transition
of a sound history. It proves the following for any fixed pool size.

| Eventual outcome | Necessary and sufficient conditions |
| --- | --- |
| Constant error list | Pre-spawn cutoffs eventually stop. |
| No work in the retry projection | The list becomes constant and every unfinished state has a future phase change. |
| No deferred or awaiting entry | Both preceding conditions hold and no callback is ever missing. |
| Empty list | The list becomes constant, unfinished work gets a future change and no permanent issue occurs anywhere in the history. |

A cutoff changes one present row from awaiting receipt to deferred.
The proof works even when two IDs share a display name. In the other
direction, after the last cutoff the work bound eventually stops
decreasing. A task cannot disappear without changing the underlying
phase, so the visible list is then fixed.

The sampling qualification matters. `sparse` observes every fourth
state of the expiry cycle above and always sees one deferred entry.
The full list keeps changing. In `lost_callback` the last task has
disappeared, the owner keeps polling and there is no remaining live
work. The list still contains an awaiting receipt. Neither result
infers progress from two identical CLI reports.

## Disposal replay

A lease starts with one pending command. A funded drain may submit that
command after process and output quiescence. The task retains ownership
through publication, including when the waiter disappears. Only a proven
cutoff before spawn returns the command to pending. A terminal failure or
unknown outcome remains visible without authorizing another start.

[Lean](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentDisposalModel.lean)
proves at most one accepted child start over arbitrary input histories,
preservation of terminal results, observer independence and noninterference
between IDs. Its generators include broken transitions for missing drain
evidence, omitted deadlines, lost results and cancelled waiters.
The [delivery model](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentDisposalDelivery.lean)
decides which acknowledgement releases a batch. The
[resolution model](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentDisposalResolution.lean)
combines the response with cancellation and archive evidence. The
[Quint report checks](../../../../formal/quint/environment_disposal_report.qnt)
exercise those decisions without scheduling a worker.

[Quint](../../../../formal/quint/environment_disposal.qnt) samples two
leases. In 5,000 traces of 24 steps, 872 registered worker zero again
after a cutoff, 4,222 lost a waiter with active work and 198
reached mixed outcomes. In 17 traces worker zero failed and worker one
timed out. In 84 traces the first release succeeded and only the second
remained deferred. The observer that erased a failure violated Safety.
These are simulation results. They do not prove scheduler fairness.

The [Rust adapter](../../../../crates/hoimin-cli/src/process/environment/tests/disposal.rs)
reserves one or two IDs, drives `ProcessHandler::drain_for_shutdown` across clones
and counts actual child receipts. It injects missing evidence, holds a
registration barrier or pauses the child after startup. It compares two
successive reports to the [generated expectations](../../../../formal/HoiminOracle/corpus/environment-disposal.jsonl).
The initial 17 cases found 11 mismatches on the original implementation.

| Minimal history | Original observation | Required observation |
| --- | --- | --- |
| Destroy exits nonzero, drain again | Second report omitted the failure | Both reports retain it |
| No time before registration, then a funded drain | No child started | Deferred, then one start |
| Waiter dropped at the admission barrier | Clean report with zero child receipts | Task continues and publishes one result |
| Deadline expires before spawn | Obligation lost | Later funded drain may start the child |
| Concurrent observer exhausts its budget | Generic error without an ID | Unconfirmed result naming the ID |
| Started child times out, drain again | Error disappeared | Unconfirmed on both observations |

The original 19 schedules matched after the fix, including two additional cases
where the observer leaves after the running child signals readiness.
The fixture uses the test binary as a child. It observes local process
behavior and in-memory ownership only. Remote effects, restart recovery
and OS scheduling guarantees remain outside this model.

### One batch per shutdown call

The old Quint model admitted a second registration during the same call.
Acquire the lock, confirm both drain conditions, register both commands
and expire both before spawn. The registry is now idle and both commands
are pending. The old guard allowed another registration at step seven.
In [Pool.shutdown](../../../../crates/hoimin-cli/src/process/environment.rs),
each lock owner calls `submit_pending` at most once. The regression
`sameOwnerRetryTest` failed before the model correction. `reusedGrantTest`
still detects a deliberately repeated submission.

The [Lean batch model](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentDisposalBatch.lean)
uses any fixed number of allocated IDs. For any accepted finite history,
one lock acquisition permits at most one submission. A submission requires
funding, both drain certificates and no registered or running child. It
registers exactly the pending IDs. For each ID, the registration count
equals the number of pre-spawn cutoffs plus one if the command is no
longer pending. The actual launch count matches the local history and
is at most one. Losing a receipt after launch leaves the command spent.
Neither losing a waiter nor publishing a peer result erases a terminal
outcome.

| Check | Evidence and boundary | Mode |
| --- | --- | --- |
| Same owner, repeated attempt | Quint counted 465 traces where a submitted batch settled with a deferred command before the owner left. All 73 tests passed. | model-only |
| Cross-model replay | The [checker](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentDisposalITF.lean) matched 186 transitions across four sampled traces and six 15-step schedules. It checks all fields against 26 possible inputs. Once observation is recorded, leaving an idle pool and observing it again have the same snapshot. | model-only |
| Held waiter and two commands | `held_cutoff` lets one child exit 75, advances the clock before its peer starts and keeps the original waiter. Its report retains the failure and defers the peer. Two more drains retain both failures, with one launch per ID. | internal-fixture |
| Public results | The SQLite CLI replay covers ten managed runs and ten paired diagnostics. The private admission barrier and clock are outside that interface. | strict |

The [formal checks](#formal-checks) reject a renewed grant, resubmission
of a failed peer, lost detachment evidence and an erased cutoff. The
guarded incremental build took 5.96 s at 789,664 KiB peak sampled RSS.
Replay took 0.24 s, within the 20 s and 2 GiB limits. The model treats
deadline decisions and process evidence as inputs. It makes no claim
about elapsed wall time or the cause of a missing receipt.

### Why one grant can represent a registry walk

[Pool.submit_pending](../../../../crates/hoimin-cli/src/process/environment.rs)
holds the registry mutex while walking the leases. A child registered
early can start before a later lease is visited. Publishing a result,
returning a command and taking a snapshot all need the same mutex.
The shutdown owner cannot hand off the lock during this synchronous
walk. A process or output failure can still affect the next grant.

The [registration refinement](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentRegistration.lean)
represents a funded call by a list of indices left to visit. Its abstract
state completes registration of every pending ID on that list. A visit
therefore changes no abstract state. Child starts and loss of either
certificate commute with completing the remaining registrations.
`atomic` erases the visits from every accepted execution that releases
the lock. The resulting retry history has exactly the same final state.
`visit_count` accounts for the remaining indices, and `realize` constructs
a walk of exactly one visit per ID for any accepted atomic grant.

The smallest partial snapshot needs two pending commands. After one
visit a reader bypassing the mutex sees one awaiting and one deferred
ID. A reader after unlock sees two awaiting IDs if no publication
intervenes. Quint's `tornReadTest` detects the difference. The other
controls block a premature read, publication and launch of an unvisited
ID. The Lean generator also loses output evidence after the first
launch, then checks the second registration, publication, cutoff,
observer handoff and refusal of a new grant.

These are model-only checks of the locking discipline. The model
records results when published under the mutex and does not predict
when an OS child exits. It assumes the walk runs to completion without
a panic or poisoned lock. The guarded proof build took 2.86 s at
694,304 KiB peak sampled RSS. The nine public results use only
`propext` and `Quot.sound`.

### Guard loss before registration finishes

[The callback-loss extension](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentOrphanRegistration.lean)
allows an already registered task to disappear while the walk still
holds the mutex. Dropping its activity guard needs no registry write.
The projection completes outstanding visits but retains the separate
record of lost callbacks. `exact_iff` proves both directions for any
pool size. Erasing visits from a completed walk yields a single grant
and an accepted continuation with the same final state. Every accepted
grant and continuation also has a schedule that visits all IDs before
starting the children.

In `temporary_zero`, the first task starts, loses output evidence and
disappears. The second worker has yet to be visited. The guard count is
zero and one command is deferred. The next visit raises the count to
one even though further grants are blocked. Inferring stability from
this partial registry would be incorrect. Neither the observer nor a
new owner can enter during the walk. Six [Quint tests](../../../../formal/quint/environment_orphan_test.qnt)
check the gap, both losses before launch, a premature loss, owner
handoff and the difference between a protected and unprotected read.

The [private Rust test](../../../../crates/hoimin-cli/src/process/environment/tests/disposal/orphan.rs)
uses a retained handle to a stopped runtime. A zero budget leaves two
deferred commands. A funded call registers both without polling either
cleanup task. The completed call reports two awaiting receipts, both
supervisor confirmations and a separate failure to run the close job.
On a live runtime two further calls clear the close error, preserve both
issues and register no more destroys. Neither child starts. This tests
the observations after the walk. The intermediate counter and the
post-launch loss schedule are model-only.

### Losing evidence between batches

[Cleanup authorization](../../../../crates/hoimin-cli/src/process/mod.rs)
checks supervisor evidence again for each grant. The first drain can
establish quiescence, register two commands and publish a failure for
one. If reaping or output collection then fails while the other command
is registered, its pre-spawn cutoff leaves work pending. The original
batch model alone would admit a funded retry by the next owner.

The [retry proof](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentRetry.lean)
projects each accepted history onto the batch model. Once either flag
is set, `no_resubmit` excludes every later submission. For each returned
ID, `deferred_forever` preserves the deferred report and proves zero
subsequent launches. An already admitted peer can still finish. A
waiter's timeout alone leaves both flags unchanged.

In 5,000 seeded 24-step simulations, `faultStep` reached a blocked
retry in 2,068 traces and a valid retry in 16. The model-only
`staleGrantTest` bypasses the evidence check and violates safety.
The Lean checker also rejects histories that clear a flag on observation.
In the Rust internal fixture, `cutoff_lost_reap` and `cutoff_lost_output`
inject the corresponding supervisor flag while the second task is paused.
Two further funded drains retain the failed and deferred reports,
the exact missing evidence and the original launch counts. The fixture
injects the observation directly. It does not induce an OS reaping error.

### Which partial states can still finish

The [reachability proof](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentReachability.lean)
takes a registry with the original drain certificates and asks whether
there exists a continuation. This differs from asking whether every
execution will make progress. `finish_iff` requires intact evidence or
no pending commands. A registered child can still launch after evidence
loss. If it instead expires, a new grant is needed and the command can
remain deferred forever.

`best_case` constructs one continuation for all IDs together. It uses
at most three times the remaining local milestones from the cooperative
progress proof. It assumes the required funding, successful child starts
and complete successful results. Every pending or awaiting issue then
disappears, and every published failure remains exactly as observed.
`unavoidable` proves those same failures persist on every continuation.
Thus `clear_iff` adds one condition for a possible empty issue list.
There must be no published failure, including a lost receipt. An empty
environment issue list still says nothing about a failed supervisor
certificate or safe workspace removal.

The executable checks all 972 combinations of two ordered slots,
three owner states and both loss flags. The nine slot representatives
are owed, registered, running, rejected, lost, exit zero, exit 75,
timeout and exit zero with incomplete output. These inputs include
synthetic states. Each candidate plan must first settle in the batch
model. With loss checks enabled 819 plans settle, and 153 are blocked.
All successful plans preserve the original flags and all slot results.
The guarded proof build took 3.09 s at 696,784 KiB peak sampled RSS.
The full sensitivity check took 1.33 s at 63,520 KiB. All five public
results use only standard Lean axioms.

The model-only Quint checks contrast two live registrations after loss
with a single returned command. They retain an incomplete receipt when
its peer retries successfully. In the 5,000 fault simulations, 4,367
traces visited a state with lost evidence, active tasks and no new grant
required. A trace can subsequently reach a blocked retry.

### Zero launches and retry permission

[Cleanup.submit](../../../../crates/hoimin-cli/src/process/mod.rs) returns
the command only for `process.deadline.before_spawn`. A supervisor can
also reject a request before starting a child. In that case
`Pool.submit_pending` retains the failure and consumes the command.
The earlier model could represent zero launches only with a pending
or registered command. It could not express this settled failure.
The smallest local counterexample to "zero launches permits retry"
is a funded admission followed by an argument rejection. The ID goes
from `owed` to `registered` to `rejected`. A second funded admission
leaves it rejected. This gap was in the model. The implementation
already retains the failure.

| Event | Quint phase | Lean state and observation | Later funded drain |
| --- | --- | --- | --- |
| Deadline before spawn | `Owed` | `owed`, `deferred` | May register again |
| Definite rejection before spawn | `Rejected` | `rejected`, `preSpawnFailure` | Retains failure with zero launches |
| Lost receipt after launch | `Unknown` | `lost`, `missingReceipt` | Retains uncertainty with one launch |

In the batch model without task loss, for an initially pending pool
with no work still in flight at the end,
`settled_rejection_iff` proves that a rejection occurred exactly when the
ID has zero launches and one more registration than pre-spawn cutoffs.
`rejected_suffix` proves that every accepted continuation preserves the
failure and adds zero registrations for that ID. These are model proofs.
In the Quint samples, 407 traces reached a rejected worker zero alongside
a re-registered peer and 430 reached a rejection after a retry. In
`rejectionStep` the workers finish with one and three registrations.
The Lean replay rejects fabricated launches, renewed registrations and
an erased failure.

The internal fixture injects an empty argument vector into the reserved
destroy request. It checks the exact `process.argv.empty` error. This
injection bypasses public configuration validation. In `rejected_cutoff`
two identical commands reach the entry barrier. One fails and the other
expires. The next drain admits exactly one task, with the deferred ID.
The last drain admits none. A second schedule pairs the rejection with
a real child exiting zero. The entry barrier detects a repeated attempt
even if no child would write a receipt. Other supervisor errors remain
fixture failures. A generic supervisor error alone cannot establish
whether a child started.

### When the destroy task disappears

A missing publication is a fourth case in the table above. The callback
in [Cleanup.submit](../../../../crates/hoimin-cli/src/process/mod.rs)
owns the only path back to a pending command. If the runtime drops the
task before that callback, the registry retains `AwaitingReceipt`.
Its activity counter can fall to zero. This is different from dropping
the owner that was waiting for a report. The latter leaves registration
and publication with the supervised task.

The [Lean model](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentOrphan.lean)
records which callbacks were lost. The retry projection consumes the
same authority as rejection before launch or receipt loss after launch.
This choice preserves counts and grants. It never supplies a supervisor
error or a terminal receipt to the observer. The physical issue, even
under the same ID, does not identify the launch count. For any accepted
continuation, that ID remains in the report, with zero new registrations
and launches. At the point of loss its registrations equal its
pre-spawn cutoffs plus one.

`identical_reports` exhibits the same two issues before and after a
task disappears at entry. One ID is awaiting a receipt and one is
deferred. The first snapshot has a live registration. The second permits
a new grant for the deferred ID alone. The original batch theorem
`busy_iff_awaiting` applies to the retry projection. For physical
reports, `live` requires at least one awaiting receipt whose task has
survived. At the next grant a previously awaiting ID registers again
exactly when its own cutoff intervened.

[Settlement](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentOrphanSettlement.lean)
distinguishes three possible outcomes after the initial drain.
These are existence results under the funding and success assumptions
of the retry model.

| Outcome | Necessary and sufficient condition |
| --- | --- |
| No remaining work | The supervisor evidence is intact or no deferred command needs another grant. |
| No deferred or awaiting reports | No remaining work is achievable and no callback has been lost. |
| No issues at all | No remaining work is achievable and neither lost callbacks nor permanent errors must be retained. |

The [Rust fixture](../../../../crates/hoimin-cli/src/process/environment/tests/disposal/orphan.rs)
keeps a handler clone outside the runtime and never abandons a live
child. It drops the first waiter and expires one command. It releases
or interrupts the other task at a barrier. It then observes both
guards, issues and child counts, with zero budget and across two
funded drains. The four rows below use the same commands and normalize
the two worker IDs by the observed cutoff.

| Other task | Output evidence | Retained issue after retry | New registrations for this ID and its peer |
| --- | --- | --- | --- |
| Lost at entry | Intact | Awaiting receipt | 0 and 1 |
| Released at entry after cutoff | Intact | None | 1 and 1 |
| Lost after reap before output join | Failed | Awaiting receipt and peer deferred | 0 and 0 |
| Released after reap | Intact | None | 0 and 1 |

The [Quint model](../../../../formal/quint/environment_orphan.qnt)
starts with two pending commands and an acquired owner. It omits
acquisitions that could produce no grant. It passed 17 tests and
5,000 sampled histories through 24 steps. In 663 histories a peer
received more registrations than a task lost before launch. In 216 a
returned command remained blocked after all tasks stopped. Both tasks
disappeared in 878 histories. Returning authority on loss violated
Safety. [Lean replay](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentOrphanITF.lean)
matched all 79 transitions in four sampled and four directed histories
and rejected six single-row alterations. This fixture keeps the registry
in memory. It makes no claim about recovery after a process crash.

### Shared deadline for destroy and backend close

[Pool.shutdown](../../../../crates/hoimin-cli/src/process/environment.rs)
holds the shutdown owner through authorization, submission and the
wait for backend close. The blocking job holds a separate permit. A
dropped waiter releases the owner while the job can still run. A
second owner checks cleanup admission *before* waiting for that permit.

[Stability](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentOrphanStability.lean)
characterizes a sound, drained registry whose per-ID issues cannot
change in any continuation. It has no active cleanup tasks and either
no deferred commands or a permanent loss of supervisor evidence. A
lost callback can leave an awaiting receipt in this state. A live
callback can still publish, including when evidence has been lost.

[The shared deadline proof](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentBackendClose.lean)
uses the complete registry walk and the same deadline for refreshed
commands and close. It assumes that a clock read causing a published
cutoff is no later than the owner's subsequent close check. The final
read is needed only when entry succeeded and setup reached it. Any
cutoff after the walk consumes the close budget, including at equality.
Without a cutoff the grant consumed every pending command. If a loss
of evidence prevented the walk, future grants are already blocked.

Consequently, a funded close at zero activity implies stability even
before the blocking job starts. No continuation can register another
destroy or launch one. The ordered error payload is fixed. A permit
held by a running job also blocks a second close. These conclusions
assume the caller stopped dispatch and retained the sealed pool.
`split_deadline` gives close alone one extra tick. The first owner can
then leave a running close and a second owner can launch a destroy.
`deferred_close` retains a pending command under lost evidence while
allowing close. Both are checks on the model.

### When a queued close retains the permit

Occupy the only blocking thread, submit close and drop the waiter.
The backend call count is still zero. The next owner can acquire the
shutdown lock, but it cannot acquire the close permit. The queued
closure still holds it. The first model conflated cancellation with
disposal of that closure. This was a model defect.

The [permit ledger](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentBackendPermit.lean)
separates submission, cancellation, disposal, entry, return and a
waiter's timeout. For any accepted history, submissions equal discarded
jobs plus completed calls plus one if the permit is held. Attempts equal
completed calls plus one if a call is running. Between cancellation
and the next submission a retry can enter the queue exactly when the
old closure has been discarded and the new deadline has yet to pass.
Any number of callers can miss the permit with zero backend calls.
The registry proof still forbids new cleanup work while callers wait.
These results give no bound on when the blocking queue will release
a cancelled job. A cancellation here occurs before entry. Once a call
starts it can finish after the waiter leaves.

[Quint](../../../../formal/quint/environment_backend.qnt) bounds the
registry to two IDs and backend starts to two. It samples owner
acquisition once prior cleanup tasks have left. A peer that passed its
final clock read can still launch after a cutoff. All 22 tests passed.
The controls renew only the close budget, forget a running call or
release a cancelled job's permit too soon. Among 5,000 samples through
24 steps, 1,034 had a detached running close and 279 completed two
closes. In 3,341 samples a cancelled job retained its permit. In 497
the cancellation blocked a waiter before any backend call. In 950 a
call ran after disposal of an earlier job. [Lean replay](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentBackendITF.lean)
matched 12 histories and 245 transitions. The nine corruption checks
rejected 11 single-row changes. Building the permit proof under the
guard took 1.78 s at 738,528 KiB peak sampled RSS.

[The Rust fixture](../../../../crates/hoimin-cli/src/process/environment/tests/disposal/orphan/backend.rs)
uses eight directed traces. The four loss and control schedules above
exercise zero, one or two new registrations. A fifth holds the original
owner through two cutoffs. That owner reports expiry and starts no
close. In each of these five schedules the next funded owner reaches
the blocking close barrier. The fixture drops that waiter and checks
both locks, cleanup activity, child starts, environment issues and
close attempts before and after another owner's timeout.

Three more traces use one blocking thread. In `cancelClose` the caller
drops the first wait. In `expiryClose` a paused clock expires it.
In both cases a second owner times out before the blocker is released.
In `freedClose` the blocker leaves while that successor can still
acquire the permit. Only the fresh closure may enter. All three
schedules passed 60 repetitions. Subsequent funded attempts kept the
same registry issues. The fixture controls the blocking queue and
clock at specific barriers. The measurements give no guarantee about
OS scheduling or backend behavior after process exit.

### Refreshing admission on each cleanup attempt

[Cleanup.submit](../../../../crates/hoimin-cli/src/process/mod.rs) replaces
the cancellation token, removes the worker's start gate and installs
the current shutdown deadline. The [Lean admission model](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentCleanupAdmission.lean)
keeps the hook payload abstract. It reuses the entry and spawn reads
from `AdmissionReads`. Replacing the inputs twice has the same effect
as supplying the last deadline directly.

For a registered ID, `retry_iff` proves that exactly two paths return
the command. The entry read can reach the deadline, or setup can succeed
and the final read can reach it. Equality expires the grant. With a
monotone clock, launch requires successful setup, a final read strictly
before the deadline and a successful OS spawn. Setup failure between
the reads consumes the command. This result allows a detached waiter
and preserves every other ID.

The internal fixtures start with a cancelled worker, a closed gate
and an expired run deadline. They drop the waiter, advance Tokio time
to the exact cleanup deadline, inspect the returned request and cancel
its token before the next grant. These private inputs let the fixture
distinguish renewing the deadline from reusing the first request.

| Case | Paused before | First report | Funded retry | Total launches |
| --- | --- | --- | --- | --- |
| `fresh_entry` | Entry token read | Deferred | Clean | 1 |
| `fresh_setup` | Resource setup after argv validation | Deferred | Clean | 1 |
| `fresh_invalid` | Entry token read with empty argv | Deferred | Rejected before spawn | 0 |

The Rust adapter matched all three cases and verified that the final
observation starts no task. The model-only controls distinguish each
stale input and a failed spawn. The generator rejects a proposed
setup pause with empty argv because validation fails before that point.
The axiom audit of all six admission theorems found only standard Lean
axioms. OS error classification beyond the exercised cases remains
an input to the model.

### Observations during shutdown

When a competing drain exhausts its lock budget, [Pool.shutdown](../../../../crates/hoimin-cli/src/process/environment.rs)
returns the issues visible under the registry lock. The original owner
continues. A worker remains `AwaitingReceipt` from registration until
publication, even if its child has exited and output is still being joined.

The earlier Quint projection lost this distinction. Register two commands,
launch worker zero and lose its receipt while worker one waits to start.
Both IDs appeared as `Unknown`. The regression `pendingIsNotLostTest`
failed on that model. It now expects a missing receipt for worker zero
and a pending receipt for worker one.

| Observation | Representation and comparison | Mode |
| --- | --- | --- |
| Competing call before spawn | `concurrent` pauses at entry. Two reads see the same pending ID and zero starts. | internal-fixture |
| One active child, one peer already finished | `concurrent_running` holds worker zero inside the child. The peer either exits 75 or succeeds. Both snapshots name the pending worker and retain any peer failure. | internal-fixture |
| Reaped child awaiting output join | `concurrent_join` pauses after reap with one child receipt. The peer has a pre-spawn rejection. After release the owner reports exit 75 for the first ID. | internal-fixture |
| Arbitrary interleavings while the owner holds the lock | `poll` records one snapshot. The model abstracts time and treats the registry read as atomic. | model-only |

The [fixture](../../../../crates/hoimin-cli/src/process/environment/tests/disposal.rs)
checks that the original owner holds the lock across both reads and
releases it on completion. It also checks that neither read certifies
process or output drain. A running child holds two activity guards, one
for the cleanup task and one for its [supervisor](../../../../crates/hoimin-cli/src/process/blocking.rs).
Waiting for only one guard at this barrier let the held child time out.
The corrected barrier waits for both guards during execution and the
task guard alone before spawn or after reap. All five schedules matched.

In Lean, `busy_iff_awaiting` identifies exactly when a snapshot contains
a pending receipt. `published_persists` preserves every published result,
including clean removal. `erase_polls` proves that removing all competing
reads from any accepted history preserves the final registry, including
the owner's remaining grant. The replay rejects a false missing receipt,
a renewed grant, swapped IDs, an omitted ID, a stale result and a skipped
read. The proof assumes the lock remains held through the snapshot.

In the 24-step simulation, 3,789 traces returned a pending receipt on a
lock or owner timeout and 151 of those also reported a failed peer.
One trace reached `retryWithDetach` at this depth and five reached it at
32 steps. Both simulations passed `Safety`.

### Successive owner deadlines

A shutdown owner can exhaust its budget in [finish_shutdown](../../../../crates/hoimin-cli/src/process/mod.rs)
after submitting destruction. The next owner can acquire the lock while
the earlier task remains active. Its own budget may then expire inside
`authorize_cleanup`. Both calls can return the same pending receipt.
Only the supervised task can publish a result or return its command.

The earlier model could drop a waiter or read the registry while another
caller held the lock. Neither action alone represented a timeout report
from the lock owner. The new `ownerTimeout` transition records the
snapshot and releases the lock with the task still outstanding.
`handoffStep` holds one failed worker and one registration across two
such reports. A delayed pre-spawn cutoff then lets a third owner submit
only the deferred command.

| Premise | Evidence | Mode |
| --- | --- | --- |
| A sealed registry has an outstanding receipt | `timeout_handoff` proves a fresh acquisition is possible, immediate submission is blocked and another timeout can preserve the entire registry. | model-only |
| An accepted history without task loss reaches a new submission | `publication_before_submit` requires a publication for every previously outstanding ID. A launch alone leaves its receipt pending. | model-only |
| First submission after an owner timeout | `handoff_retry_iff` proves that an ID awaiting a receipt at timeout registers again exactly when its own cutoff occurred in the intervening history. | model-only |
| Task paused before the deadline check | `handoff_entry` completes one identical hook, holds its peer through both deadlines, then observes `deferred` and one retry for the held ID. | internal-fixture |
| Task paused after reap | `handoff_join` retains a rejected peer and awaits output join. The held ID publishes its original exit with no retry. | internal-fixture |

The [Rust fixture](../../../../crates/hoimin-cli/src/process/environment/tests/disposal.rs)
uses a paused Tokio clock and gives the second owner a positive budget.
It checks lock acquisition and release, the two reports, child counts,
the settled snapshot with zero budget and the identity of any retry.
Both schedules matched for exits 0 and 75. These barriers are private.
The model covers timeouts that still see an outstanding receipt and
abstracts away the interval between reading the registry and unlocking.
It does not infer from a timeout whether a child has started.

Quint reached at least two owner timeouts in 1,164 of 5,000 traces at
24 steps and 1,534 at 32 steps. The Lean replay rejected an early return
to pending, a retained lock, a retroactively changed snapshot and an
erased cutoff. The [formal checks](#formal-checks) reproduce these tests.

## Per-environment disposal evidence

A shutdown snapshot must associate each unresolved or failed release with
its own environment ID and retain the available termination and output
evidence. Only confirmed pre-spawn expiry restores permission to start.
Repeated observations and other workers cannot change a terminal result.

| Premise or observation | Lean representation | Configuration and evidence | Mode |
| --- | --- | --- | --- |
| Distinct worker allocations | Independent slots indexed by ID | The Rust fixture reserves leases and compares the IDs in child receipts and drain reports | internal-fixture |
| Deadline, waiter loss and missing evidence | Admission, cutoff, drop and observe | Paused registration, child barriers and injected supervisor evidence | internal-fixture |
| Rejection before spawn | `rejectBeforeSpawn` and a retained `preSpawnFailure` | All three empty-argument schedules matched. Only deferred IDs reached the retry barrier. | internal-fixture |
| Known loss after launch | `loseReceipt` and a retained `missingReceipt` | The model supplies the prior launch. The public error gives no such guarantee. | model-only |
| Exit and timeout in either order | Per-ID terminal receipts | Public parallel run with project hooks and CLI diagnostics | strict |
| Order of the two visible issues | Filter the registry in worker order for either assignment of handle names | Identify worker zero from the baseline test receipt and compare the full CLI diagnostic with Lean's ordered indices | strict |
| Order after an issue disappears | Reversing worker assignments can preserve a report with at most one issue | Inspect both name assignments for each receipt pair and reject a reversal when both rows are present | model-only |
| Termination and output combinations | Typed receipt projection | Direct classification of process evidence without OS scheduling | internal-fixture |
| Arbitrary peers and histories | Pointwise publication and repeated observation | Model proofs, including histories outside fixture schedules | model-only |
| Missing fixture, invalid data or harness timeout | No semantic result | Fail the replay before comparing outcomes | infrastructure-error |

The comparison excludes remote database state, process crashes of hoimin
itself, and fairness. An unconfirmed receipt cannot authorize a retry.

### Counterexample and repair

The smallest loss starts with one allocation. Admit the command, start
it and observe a timeout with complete output. The old snapshot displayed
only `unconfirmed`, just as it did while waiting for a receipt. The
`causesTest` and `incompleteTest` scenarios both rejected that projection.
The Lean example for a timed-out receipt also failed before the repair.

Before the Rust change, the CLI at `57e091d3` missed the cause in all five
ordered pairs containing a timeout. For example, an exit of 75 and a
timeout yielded both IDs but only the exit code. The pool now publishes
typed evidence. Both shutdown paths share the shell's latest diagnostic
batch. The first dispatch freezes that batch until acknowledgement.

For arbitrary integer exits and all modeled termination and output
combinations, Lean proves that the observed issue reconstructs the
terminal receipt. Only exit zero with complete output produces no issue.
Terminal observations survive arbitrary further inputs. Publications to
distinct IDs commute. The original ten negative controls cover
erased cause, ignored output, swapped IDs and overwriting a peer.
These proofs concern the model. The corpus checks selected observations
of the implementation.

The first 68 rows of the version 2 corpus cover per-ID disposal.
The Rust adapter matched 47 shutdown schedules and 12 receipt classifications. The schedules preserve the
original 19, add all nine ordered pairs of success, exit 75 and timeout,
drop a waiter during paired cleanup, expire just one registration
with and without the original waiter, hold a peer reset through the
first drain, exercise both pre-spawn rejection cases, sample competing
calls and follow tasks across successive owner deadlines.
The adapter compares IDs, typed causes, actual starts at the first
snapshot when present, and final counts after two funded observations.
The two commands in the partial cutoff are identical. The first child
receipt identifies the released worker independently of scheduler order.
The 12 classifications cross six termination examples with both output
states. The guard limited each Lean command to 20 seconds and 2 GiB.
The original generator build took 3.12 seconds and peaked at 768,768 KiB
sampled RSS. Generation and the freshness check each took under 0.25 s.

On macOS, the public CLI matched all nine strict pairs on SQLite. The
optional PostgreSQL 18.7 replay also matched exit 75 alongside timeout.
The hooks release the disposable databases before injecting either
failure. This tests reporting even when a remote change may have taken
effect. Run the [managed replay](#managed-replay) with the commands above
and the [formal checks](#formal-checks) to repeat the comparison.

### Identifying the baseline handle in a diagnostic

The hook fixture assigns its two outcomes in sorted handle-name order.
The CLI prints surviving issues in worker order. The baseline ran on
worker zero, so the baseline receipt's root identifies its handle in
the hook logs. `orderByBaseline` selects the corresponding list of
indices from the [report model](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentReport.lean).
`Pair.reconstruct` recovers the same ordered payload and `visible_iff`
keeps exactly the nonempty issues. By `reverse_iff`, the two assignments
give the same indices exactly when at most one issue survives.

The earlier adapter accepted a reversed pair of exit-75 failures.
With two distinct IDs even identical causes must retain their order.
The current comparison checks the message, severity, multiplicity and
identity of every surviving issue. Six repetitions of the ten SQLite
schedules covered 30 assignments of each baseline rank. All 60 matched.
The three additional proofs took 1.09 s at 702,240 KiB peak sampled RSS.

One earlier SQLite replay flagged the pair `timeout` and `exit:0`.
The expected single diagnostic named the first handle and reported
timeout with complete output. That adapter discarded the actual
message. The next 15 trials passed, as did the later full runs and 20
further trials of this pair with the updated adapter. This remains an
unresolved observation with incomplete capture (`infrastructure-error`).
The newer adapter retains the actual and expected diagnostics, IDs,
baseline assignment and diagnostic codes on mismatch. The original
cause is unknown.

## Formal checks

For these ten models, `tools/verify_quint.py --update` generates an index
beside each family of ITF files. Set the sample and scenario limits in
the Python model registration. For example, [interruption](../../../../formal/quint/traces/environment_interruption.json)
uses 25 transitions for samples and 19 for the scheduled paths. The
[Lean reader](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentTrace.lean)
reconstructs every successor and checks each scheduled path against an
independent list of events. The [Rust reader](../../../../crates/hoimin-cli/tests/support/environment_histories.rs)
checks the inventory and lengths before shell selection and supervisor
replay all their histories. Other process fixtures select the schedules
their barriers can drive. Adding a file alone cannot extend coverage.

The ten models passed their tests and 85,000 sampled runs across the
13 simulation commands below. Each deliberately broken variant produced
a counterexample. Lean replayed 40 sampled and 76 directed histories
from the checked-in Quint traces. The transition counts exclude each
initial state.

| Quint model | Tests | Histories | Transitions |
| --- | ---: | ---: | ---: |
| `database_isolation` | 21 | 10 | 61 |
| `managed_environment` | 61 | 11 | 115 |
| `environment_selection` | 27 | 18 | 159 |
| `environment_contention` | 30 | 8 | 172 |
| `environment_supervisor` | 19 | 20 | 295 |
| `environment_interruption` | 14 | 9 | 156 |
| `environment_sticky` | 11 | 10 | 280 |
| `environment_orphan` | 17 | 8 | 79 |
| `environment_backend` | 22 | 12 | 245 |
| `environment_disposal` | 73 | 10 | 186 |
| **Total** | **295** | **116** | **1,748** |

Sampling left four observations uncovered in the ordinary schedules.
The directed schedules `gapStep`, `lostResetStep`, `betweenStep` and
`longestStep` reached `complete`, `staleReset`, `saturated` and `longest`
respectively. Switching the interruption model to `ownerStep` also
reached `staleReset` seven times in 5,000 samples. The simulations
do not exhaust all schedules. The pinned Quint runner warns that
`--witnesses` is deprecated. The commands retain it to count each
observation over the entire sample. The Python driver below performs
the type checks, runs each test suite with seed 1172 and at most
250 samples per test, checks the negative controls and compares the
generated traces with the saved files.

After installing the pinned tools, reproduce the model checks from the
repository root. Use the same resource guard as CI for Lean. The
following block lists local imports before their clients and builds
one module at a time, including the standalone proofs. A single
incremental build of the managed generator once hit the 2 GiB guard
at 2,118,528 KiB when Lake rebuilt multiple dependencies concurrently.
The serial build passed with the same limits.

Before adding `environment_supervisor`, a clean build in the order used by the
[Lean audit job](../../../../.github/workflows/ci.yml) covered 663
modules, the root module and the library. All 665 guarded invocations
succeeded without warnings. The longest took 9.48 s and the largest
sampled RSS was 1,506,336 KiB. Each command had 20 s and 2 GiB.

With a second empty build directory, the focused Lean commands below
built 133 modules and then ran 25 generator builds and checks. These
included 12 corpus comparisons, five sensitivity checks and three
trace checks covering the original nine models. All 158 commands passed within
3.994 s and 1,224,416 KiB sampled RSS per invocation.

```sh
set -e
(
  cd formal/quint
  q=node_modules/.bin/quint
  sample_depth() {
    node -p "require('./traces/$1.json').samples.maxSteps"
  }
  run_sample() {
    model=$1
    shift
    depth=$(sample_depth "$model")
    "$q" run "$model.qnt" --backend=typescript --seed=1172 --max-steps="$depth" "$@"
  }
  run_sample environment_orphan --max-samples=5000 --invariant=Safety --verbosity=2 \
    --witnesses missing blocked idleMissing retryPeer doubleLoss finalReports recovered
  run_sample environment_backend --max-samples=5000 --invariant=Safety --verbosity=2 \
    --witnesses expiredGrant closeBlocked closeMissing detached waited retried late \
      heldAfterCancel blockedByCancel ranAfterDiscard
  for steps in "$(sample_depth environment_disposal)" 32; do
    "$q" run environment_disposal.qnt --backend=typescript --seed=1172 \
      --max-steps="$steps" --max-samples=5000 --invariant=Safety --verbosity=2 \
      --witnesses retry lostWaiter mixed retained differentCauses partialCutoff bothIncomplete \
        awaitingNextOwner retainedPeer retryWithDetach rejectedPeer rejectedAfterRetry \
        reportedBusy reportedMixed sincePublished repeatedTimeout
  done
  run_sample environment_disposal --max-samples=5000 --step=faultStep --invariant=Safety \
    --verbosity=2 --witnesses blockedRetry retry repeatedTimeout admittedAfterLoss
  run_sample environment_selection --max-samples=5000 --invariant=Safety --verbosity=2 \
    --witnesses plain stale unknown pending released staleCopy emptyClose plainDrift
  run_sample environment_contention --max-samples=5000 --invariant=Safety --verbosity=2 \
    --witnesses detached refused overlap lateRelease unread settled complete
  run_sample environment_supervisor --max-samples=5000 --invariant=Safety --verbosity=2 \
    --witnesses sealedLive pending stale retried expiredBusy expiredQuiet blocked repeated cutoff
  run_sample environment_interruption --max-samples=25000 --invariant=Safety --verbosity=2 \
    --witnesses unstarted interrupted staleReset owed blocked settled bothLost
  run_sample environment_interruption --step=ownerStep --max-samples=5000 --invariant=Safety --verbosity=2 \
    --witnesses interrupted staleReset owed blocked settled bothLost
  run_sample environment_sticky --max-samples=5000 --invariant=Safety --verbosity=2 \
    --witnesses splitRead bothLate saturated afterLoss bothFailed settled longest
  run_sample managed_environment --max-samples=5000 --invariant=Safety --verbosity=2 \
    --witnesses started overlap interrupted quarantined cancelling released detected partial leaked peerBlocked failureWithPeer settled baselineFailure baselineTimeout lateExit peerErrors partlyUsed clean memoryLimited processLimited
  run_sample database_isolation --max-samples=5000 --invariant=Safety --verbosity=2 \
    --witnesses started overlap interrupted quarantined cancelling released detected
)
python - <<'PY'
from tools.verify_quint import MODELS, verify

for index, model in enumerate(MODELS, 1):
    if model.replay_index:
        verify(update=False, simulate_only=True, shard=(index, len(MODELS)))
PY
(
  cd formal/HoiminOracle
  check_isolation() {
    python tools/lean_resource_guard.py --timeout-seconds 20 --rss-limit-mib 2048 \
      --sample-ms 200 --stats "${TMPDIR:-/tmp}/database-isolation-lean.json" -- "$@"
  }
  isolation_modules=$(python - <<'PY'
from pathlib import Path

seen = set()

def emit(module):
    if module in seen:
        return
    seen.add(module)
    file = Path(*module.split(".")).with_suffix(".lean")
    for line in file.read_text().splitlines():
        if line.startswith("import HoiminOracle."):
            emit(line.split()[1])
    print(module)

for stem in ["DatabaseIsolation", "Managed", "Environment"]:
    for file in sorted(Path("HoiminOracle").glob(stem + "*.lean")):
        emit("HoiminOracle." + file.stem)
for module in ["HoiminOracle.WorkerSettlementRecovery", "HoiminOracle.DispatchRegistrationProofs",
               "HoiminOracle.Cli.RunFingerprintAuditMain", "HoiminOracle.Cli.MutationScoreExitPolicyAuditMain",
               "HoiminOracle.Cli.DatabaseIsolationAuditMain", "HoiminOracle.Cli.ManagedEnvironmentAuditMain",
               "HoiminOracle.Cli.EnvironmentDisposalAuditMain"]:
    emit(module)
PY
  )
  printf '%s\n' "$isolation_modules" | while IFS= read -r module; do
    check_isolation lake build "+${module}:o" || exit 1
  done
  check_isolation lake build generate_run_fingerprint
  check_isolation lake exe generate_run_fingerprint -- --sensitivity
  check_isolation lake exe generate_run_fingerprint -- --check corpus/run-fingerprint.jsonl
  check_isolation lake build generate_mutation_score_exit_policy
  check_isolation lake exe generate_mutation_score_exit_policy -- --sensitivity
  check_isolation lake exe generate_mutation_score_exit_policy -- --check corpus/mutation-score-exit-policy.jsonl
  check_isolation lake build generate_environment_disposal
  check_isolation lake exe generate_environment_disposal -- --sensitivity
  check_isolation lake exe generate_environment_disposal -- --check-quint ../quint/traces
  check_isolation lake exe generate_environment_disposal -- --check corpus/environment-disposal.jsonl
  check_isolation lake exe generate_environment_disposal -- --check-completion corpus/environment-completion.jsonl
  check_isolation lake build generate_managed_environment
  check_isolation lake exe generate_managed_environment -- --sensitivity
  check_isolation lake exe generate_managed_environment -- --check-quint ../quint/traces
  check_isolation lake exe generate_managed_environment -- --check corpus/managed-environment.jsonl
  check_isolation lake exe generate_managed_environment -- --check-inputs corpus/environment-inputs.jsonl
  check_isolation lake exe generate_managed_environment -- --check-selection corpus/environment-selection.jsonl
  check_isolation lake exe generate_managed_environment -- --check-admission corpus/environment-admission.jsonl
  check_isolation lake exe generate_managed_environment -- --check-binding corpus/environment-binding.jsonl
  check_isolation lake exe generate_managed_environment -- --check-routing corpus/environment-routing.jsonl
  check_isolation lake exe generate_managed_environment -- --check-sparse corpus/environment-sparse.jsonl
  check_isolation lake build generate_database_isolation
  check_isolation lake exe generate_database_isolation -- --sensitivity
  check_isolation lake exe generate_database_isolation -- --check-quint ../quint/traces
  check_isolation lake exe generate_database_isolation -- --check corpus/database-isolation.jsonl
)
cargo test --locked -p hoimin-cli --lib -- process::environment::tests shell::finalization fingerprint_inputs::tests
cargo test --locked -p hoimin-cli --lib -- shell::tests::shell_drain shell::tests::dispatch_registration shell::tests::cancellation_gate
cargo test --locked -p hoimin-cli --lib -- shell::tests::selection_trace::selection_traces_match_real_reservations --exact
cargo test --locked -p hoimin-cli --lib -- process::tests::output_join_evidence_matches_lean --exact
```

The wider Rust check below passed 3,942 CLI library tests with 63
ignored by default. All 761 tests in the selected core targets passed.

```sh
cargo test --locked -q -p hoimin-cli --lib -- --test-threads=4
cargo test --locked -q -p hoimin-core --test machine \
  --test lean_mutation_score_exit_policy_oracle --test lean_report_sequence_oracle \
  --test report_status --test report_closed_wire -- --test-threads=4
```

For `environment_selection`, Quint passed 27 tests. Among 5,000 sampled
traces, 37 detected a stale managed copy after the live files were
restored, 698 rejected a plain run after an original changed, 70 closed
a named run without reserving a worker and 65 submitted a handle for
disposal. All eight observations occurred. Ignoring the seed
at verification violated Safety. The fingerprint corpus checks 40
preimages, including two names with identical other inputs. Only selected
environments add tag 14.

For `managed_environment`, Quint passed 61 scenarios and 5,000 sampled
traces through 24 steps. Observations included 20 overlapping schedules,
222 baseline failures by exit and 213 by timeout. Memory and process
limits occurred in 331 and 280 traces respectively. In 123 traces a
worker awaited destruction while a peer was still active during shutdown.
Of these, 64 involved preparation failure. Late test results occurred in
336 traces and two failed preparations in 13. Settlement occurred in
4,994 traces, including 3,623 with exactly one allocated worker. In
3,082 traces the drained pool had no outstanding or failed disposal.
Skipping the baseline reset violated Safety. The [worker shutdown](#worker-shutdown)
checker replayed 115 transitions across four sampled histories and seven
directed schedules. The guarded incremental generator build took 3.30 s
with peak sampled RSS of 815,696 KiB. Replay took 0.23 s. Each command
had a 20 s and 2 GiB limit. These checks assume accurate evidence and
distinct IDs. Scheduling fairness and crash recovery remain external.

### Database phase and private rows

The `database_isolation` simulation now includes failed and expired
baselines in its ordinary step relation. Quint passed 21 tests. With
seed 1172 and a limit of 24 steps, 5,000 samples included 1,241 active
worker-zero readers, 29 overlaps, 230 interrupted leases, 161 quarantines,
450 cancellations with active readers and 24 detections. All 5,000
reached release. Skipping the baseline restore violated Safety.
The directed tests also detect a peer overwrite and stale state
after a timeout. These are simulation results.

The [session proof](../../../../formal/HoiminOracle/HoiminOracle/DatabaseIsolationSession.lean)
covers every accepted finite prefix with any fixed number of workers.
It projects each update onto a reachable private pool. Starts see
the seed and returning readers see their own committed value. No
accepted operation sets the contamination flag. While the baseline
is open, the score remains zero and other workers retain their seed.
Infrastructure failure closes admission. Release requires all readers
to have stopped. Here `failed` denotes a failed provisioning or
reset operation. A baseline test failure stops without scoring.

The [Lean replay](../../../../formal/HoiminOracle/HoiminOracle/DatabaseIsolationITF.lean)
matches six fields of each Quint snapshot against the successors
of 19 commands on two workers. It translates seed −1 and worker
indices 0 and 1 to the model's zero seed and positive writer labels.
The four sampled and six directed histories cover 61 transitions.
One schedule leaves a peer reading through timeout, restore and
reuse. Another loses a reset with an active peer and ends with a
leak. Eleven single-snapshot corruptions were rejected. Replacing
the baseline failure trace with a valid timeout passed as a sample
and failed as the required directed history. Changing the variable
list, adding an unexpected trace, truncating a live prefix and
altering an index or a row also failed on temporary copies.

The [paired tests](../../../../formal/quint/database_isolation_test.qnt)
compare two views only on their common schedules. A preallocated
database requires a restore on worker zero before testing. With
managed handles the peer can already start after a successful
baseline. The scheduler's workspace restoration and a hook's
database reset are separate decisions. Swapping a worker at
launch or hiding a timeout can preserve both local safety
predicates and still fail the correspondence check.

An additional local run used the runner's default sample count.
It passed all 21 tests in 65 s, including 10,000 executions of each
of the six paired tests. Repeating a directed test need not cover a
new history.

```sh
(cd formal/quint && node_modules/.bin/quint test database_isolation_test.qnt --backend=typescript)
```

Lean enumerated enabled local prefixes for eight events (three starts,
finish, timeout, restore, fail, cancel). Counts at depths 0 through 4
were 1, 5, 16, 38 and 94, for 153 transitions including duplicates.
The guarded depth-4 sensitivity run, including the new trace controls,
took 1.23 s with sampled peak RSS 60,896 KiB. The session proof build
took 2.45 s at 719,824 KiB. The six public results used only
`propext` and `Quot.sound`.
The generator checks stale baseline, stale timeout, shared identity,
retirement and indistinguishable exit codes. Imported proofs contain no
trace search. `isolation` covers all reachable worker pools, `frame` all
finite sequences of updates on other cells, and `retired_absorbing` all
enabled successors of a retired cell. `serial_equivalence` requires an
identical intrinsic exit code and a ready cell followed by the expected
writer's read. A single prevalidated seed is a premise, not a theorem about
service equivalence. Neither model proves the CLI or external service.

The focused Rust run passed 20 machine tests, including failed baseline
and mutant reset, cancellation and no further dispatch. No real remote
failure, leaked service, crash cleanup or resource exhaustion was injected.
Recheck the models before changing the ownership contract and rerun the
adapter after changing the environment, reset, command or result protocol.

## Hook execution and diagnostic routing

The phase of the hook determines its operation. The first test to use
the worker must have no influence on how a hook combines termination and
output evidence. A known exit plus an output close timeout must retain
both facts and cannot certify success. A definite output failure remains
a supervision error. A worker's command directory supplies its identity
even if the request originally named a different directory.

| Claim | Model | Implementation observation | Mode |
| --- | --- | --- | --- |
| Hook evidence is independent of the test | Origin, phase, termination, output | Build each real hook request and call the process result combiner | internal-fixture |
| The project and worker directories have separate roles | Command binding | Compare the prepared request, effective cwd and worker metadata | internal-fixture |
| Both workers preserve the same exit and timeout | Two failed destructions, no workspace receipt | macOS portable CLI with short-lived output holders | strict |
| A pending diagnostic has one owner | Normal event, fallback or retained error | Finalization tests and CLI stderr | internal-fixture |
| Arbitrary exit values and reordered model transitions | Losslessness and commutativity | Proofs and simulation | model-only |

The model assumes a known process termination for receipt preservation.
No report write can be guaranteed after the budget expires or the sink
fails. Harness failures have mode `infrastructure-error`.

### Reproduction and results

On `755c150e`, start one environment from the baseline and the other
from a mutant. Let each destroy exit 75 while another process still holds
its output open. The baseline worker returned only the output timeout.
The other worker preserved the exit and timeout. Without a workspace
receipt, both IDs appeared only in the generic finalization error.

The hook builder now assigns a dedicated execution context. This preserves
known termination on a close timeout for all hooks. Create and reset still
require complete output and exit zero. An ordinary baseline retains its
existing failure policy. If the workspace receipt is missing, outer
finalization attempts the same `environment.destroy` diagnostic once under
the remaining shutdown budget. Unacknowledged delivery leaves the message
available to the caller as an error.

The [Quint scenarios](#formal-checks)
rejected the inherited policy. All nine passed with the dedicated policy.
With seed 1172, 96 of 5,000 traces through 24 steps reached incomplete
output on both workers. The controls detect a missing cause, an exchanged
ID and loss of evidence after the observer leaves.

Lean rejected the inherited policy on exit 75 and a close timeout.
For every modeled termination, phase and worker origin, the repaired
combiner preserves termination and output completeness through observation.
The model also proves that a definite output failure yields no receipt and
that delivery has one owner given the receipt and delivery premises. The
guarded build took 5.98 s with peak sampled RSS of 781,648 KiB. Corpus
generation and checking each took under 0.25 s. Each command had a 20 s
and 2 GiB limit. No larger search was required.

The [disposal corpus](#disposal-replay)
now has 343 rows. The 275 cases beyond the 68 per-ID rows cover the following checks.

| Cases | Premises and observed result |
| --- | --- |
| 108 | Two origins × three phases × six terminations × three output outcomes. The Rust adapter checks command selection, admission and diagnostics as well as process evidence. Before repair, 18 baseline cases lost the known termination. All now match. |
| 12 | Both paths cover an empty batch, success, write and flush errors, loss of the waiter and an unrelated acknowledgement. |
| 6 | Inner and outer observations of a shared deferral contribute at most one reason. Two cases check a later observation after successful delivery-root removal. |
| 1 | Two real destroy hooks exit 75. Short-lived children hold both pipes past the output grace. The macOS CLI reports both IDs with `Exit(75)` and `CloseTimedOut` in one `environment.destroy` diagnostic. The workspace evidence determines the expected deferral count. |
| 4 | With both pipes held, the internal fixture crosses both collector outcomes for each worker. Only two confirmed joins admit workspace cleanup. |
| 16 | Unix shell executions vary cancellation during reset, the report destination and the destroy and diagnostic outcomes. |
| 80 | Each combination of primary status, archive settlement and secondary failures checks the CLI status, library error and order of recovery details with and without a later machine observation. |
| 48 | Final delivery cases vary the report failure point, archive selection, interrupt acceptance and destroy outcome. |

Run the [formal checks](#formal-checks) above and, from the repository root,
run the following commands to repeat the public comparison.

```sh
cargo build --locked -p hoimin-cli --bin hoimin
python tests/fixtures/database_isolation/managed.py target/debug/hoimin
# Optional disposable PostgreSQL replay in addition to SQLite
python tests/fixtures/database_isolation/managed.py target/debug/hoimin --postgres
```

The output-holder case runs on macOS where the portable backend is
guaranteed. Other backends can end the entire process tree before the
output grace expires. The PostgreSQL comparison includes a timeout
alongside exit 75. It does not inject inherited pipes.

### From the registry to the diagnostic

A worker can be awaiting a receipt at the first observation and absent
after a successful removal. Keeping the first snapshot would report a
stale ID. An empty observation after a write starts has the opposite
risk. Replacing the message then would lose the IDs of an unconfirmed
write. The output effect ID distinguishes the two cases.

The [report proof](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentReport.lean)
lists the current issues in worker order. For any finite registry the
list contains exactly the observed ID and cause pairs. It is empty
exactly when every slot is clear. Given distinct handle names, no name
occurs twice and a published failure keeps its cause through any
accepted batch history. Allocation of distinct names is a premise.
The guarded proof build took 3.34 s at 694,064 KiB peak sampled RSS.
The ten public results use only `propext`, `Classical.choice` and
`Quot.sound`.

Before dispatch, each observation replaces the pending message and an
empty observation clears it. A send with no pending issues consumes no
environment write. For any sequence of refreshes, sends and replies,
at most one environment write can start. Once started, the original
text survives exactly until a matching acknowledgement. Later refreshes
cannot reopen the batch. The proof treats the renderer as a parameter.

| Observation | Comparison | Mode |
| --- | --- | --- |
| Both workers awaiting, then one deferred, then success or exit 75 | Lean executes the retry history. Quint checks both paths and detects an overwrite after dispatch. | model-only |
| Three observations on each of 12 delivery routes | The [Rust fixture](../../../../crates/hoimin-cli/src/shell/finalization/diagnostics.rs) feeds typed issues to `snapshot` and checks the text against Lean, including worker order `h2, h1`, then `h1`, then `h1` or no message. | internal-fixture |
| Lost waiter, unrelated acknowledgement and another snapshot | The fixture checks the retained text, actual write count and final status. An empty snapshot here deliberately challenges the delivery state independent of registry reachability. | internal-fixture |

The fixture renders awaiting, deferred and complete exit failures.
The public CLI comparison cannot observe the intermediate snapshots.

### Diagnostic acknowledgement

A workspace receipt can prepare a diagnostic. Once an attempt starts,
only the matching output acknowledgement can release its evidence.
Losing that acknowledgement must not cause another destroy diagnostic. The
finalization error retains the unconfirmed IDs. Two observations of the
same quiescence failure contribute one reason to that error.

| Premise and observation | Lean representation | Mode and comparison |
| --- | --- | --- |
| A failed destroy with a workspace receipt, rejected write or flush | Pending payload, dispatch, no matching receipt | `internal-fixture` injects a writer in the shell, checks the returned error and counts diagnostic writes |
| Inner or outer dispatch, missing or unrelated receipt, repeated observations | Attempt ID, acknowledgement ID, retained payload | `internal-fixture` supplies controlled events and checks ownership in the finalizer |
| Repeated observation of unproven quiescence | Inner and outer flags, number of reasons | `internal-fixture` checks both observations independently |
| Two pipe holders on the portable backend | Cleanup receipt or repeated deferral, with identical hook failures | `strict` compares CLI JSON lines, workspace directories and exit status on macOS |
| Arbitrary event histories | List of dispatch and receipt events | `model-only` proves safety without a claim about real scheduling |

An unavailable fixture or malformed output is an `infrastructure-error`.
The observation boundary is an acknowledged write and flush. A failed
flush can leave visible bytes. Permanent sink failure, process death and
delivery to a downstream reader are outside the guarantee.

On `09021fa2`, rejecting the first diagnostic write after a successful
workspace cleanup returned `Ok(2)` from the shell without the affected ID.
The earlier Quint and Lean models also discarded the ID on this input.
The pipe-holder replay observed the same quiescence reason twice in one
`run.finalization.failed` message.

#### Pipe timeout and workspace cleanup

On `25be5b72` the strict replay rejected a run with both destroy errors
and no deferral. Repeating that same schedule produced both a clean
workspace with both directories absent and a deferred workspace with both
directories present. The earlier oracle inferred failure to join the
collectors from the two pipe timeouts. In `await_output`, the selected
output error and the collector join are separate observations.

The [Lean proof](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentCleanupEvidence.lean)
connects `ProcessOutput.Drain` to the destroy receipt. For any list of
drains, `no_deferral` requires intact prior evidence and every collector
joined. This assumes the other cleanup prerequisites succeeded and the
same evidence reached both observations. `indistinguishable` proves that
no function of the two hook receipts alone can predict the number of
deferrals. Quint checks all subsets of incomplete outputs and joined
collectors for two workers. Its control infers the join from the output.
The guarded Lean proof build took 0.67 s with peak sampled RSS of
197,616 KiB after dependencies were built.

The [Rust comparison](../../../../crates/hoimin-cli/src/process/environment/tests/disposal.rs)
holds both pipes and controls both collectors with a paused clock.
It checks all four pairs through `await_output`, the actual issue
classification and the shell cleanup gate. The public CLI leaves that
scheduling choice open. Its [strict check](../../../../tests/fixtures/database_isolation/managed.py)
requires the execution cleanup record to agree with both worker paths.
Removal requires zero deferral diagnostics. Deferral requires an intact
root covering both workers, no removals and one matching reason in the
final error. Both paths still require exit 2 and both IDs in a single
destroy diagnostic. Only the internal fixture directly observes joins.

Quint now enumerates both possible dispatch IDs, a matching, unrelated or
missing acknowledgement, and a second dispatch opportunity. Negative
controls accept a wrong receipt, retry an unconfirmed write or append the
same reason twice. All ten initial scenarios passed. The separate two-worker
simulation passed 5,000 traces through 24 steps with seed 1172.

Lean proves that, for any list of dispatch and acknowledgement events,
a batch starts at most one write. Its payload survives every suffix
without a matching acknowledgement. An acknowledged batch stays closed.
The generated cases also distinguish a rejected write from a failed flush.
The guarded generator build used 796,976 KiB peak sampled RSS and took
4.45 seconds. Sensitivity and corpus freshness checks passed.

The Rust adapter in `shell/finalization/diagnostics.rs` compares the
generated routes, attempt counts and deferral counts. It
drops the waiter during a blocked flush and then joins the writer. The
Unix shell test compares the ID recorded by the destroy hook with the
returned error and the diagnostic emitted when the writer recovers.
The portable replay checks for one reason in the final error while
preserving the separate workspace diagnostic.

### Cancellation and finalization

An interrupt accepted by the run machine determines exit 130 even if a
destroy hook and diagnostic delivery both fail. A secondary failure keeps
its recovery details. Requesting an archive cannot change that exit.
Late requests ignored by the machine during cleanup are distinct from
accepted stops. The archive may independently observe cancellation.

| Premise and observation | Model input | Comparison |
| --- | --- | --- |
| Accepted cancellation during reset or normal completion, with and without a named archive | Run cause and archive selection | `internal-fixture` uses the owned cancellation gate, real hooks and report destination |
| Successful or failed destroy, write or flush rejection | Hook result and response | `internal-fixture` compares the returned status, attempted diagnostic count and IDs in the recovery diagnostic |
| Other primary outcomes, archive failure, timeout or cancellation, and secondary errors | Exit evidence and ordered error list | `internal-fixture` compares the finalizer's projection and retained errors |
| Interleaved observations, receipt loss and stop ordering | Finite schedules and arbitrary suffixes | `model-only` explores evidence composition independently of real signal timing |

Fixture setup and synchronization failures are `infrastructure-error`.
The claim covers execution after preparation. It excludes forced exit
on a second interrupt, survival of external writers and successful
delivery to a permanently unavailable sink.

The shell has two observers. The CLI reads the selected exit code.
The library returns a finalization error whenever details remain, including
on cancellation. The existing worker scheduler compares that second
projection. A successful delivery-root removal also does not establish
that a later close finished within budget. The worker receipt replay
checks the outer deferral after a delayed archive operation. Both use
`internal-fixture` barriers.

At `e904bf2a`, cancellation during reset followed by destroy exit 75
and a rejected diagnostic returned 2 without `--report-out` and 130
with it. The old result type discarded the cancellation when it retained
an error. The generated shell cases reproduced the mismatch for both a
write error and a flush error.

Quint and Lean rejected that policy before the shell changed. Replaying
the worker schedules then exposed two missing distinctions. Returning
130 early could hide a library error, and a completed root cleanup could
hide a subsequent close timeout. We extended the models and generated
cases for both before repairing those paths.

Run the [formal checks](#formal-checks) and replay the generated cases
and worker schedules from the repository root.

```sh
cargo test --locked -p hoimin-cli --lib -- shell::finalization::diagnostics shell::tests::recovery_scheduler
```

All 13 Quint scenarios passed. The two-worker simulation covered 5,000
traces of up to 24 steps with seed 1172. The deliberately faulty observer
still produced a counterexample. The guarded Lean build took 6.63 seconds
with peak sampled RSS of 789,824 KiB. Sensitivity and corpus freshness
checks passed. A separate Unix signal check exercised `run` and `verify`
with and without an archive. All four returned 130 after a failed destroy
and rejection of its first diagnostic.

### Final output and cleanup

The machine can accept cancellation before the shell writes the final
record. If that write fails, the failed operation must still leave the
accepted decision available to the caller. A late request ignored by the
machine supplies no such evidence. The first cleanup request consumes the
right to attempt removal even when the operation fails.

| Premise | Model | Observation |
| --- | --- | --- |
| Cancellation during reset or ordinary execution, destroy exit 0 or 75 | Machine decision before final delivery | `internal-fixture` records the attempted summary and checks the CLI status and library result separately |
| Rejected body, newline, record flush, pre-cleanup flush, cleanup identity failure or no fault | Delivery boundary and archive result | `internal-fixture` checks the selected fault, acknowledgement, archive presence and number of cleanup requests with both destination choices |
| Arbitrary later evidence, repeated visits and abandoned waits | Lists of evidence and cleanup visits | `model-only` proves preservation of cancellation, detail order and at most one removal |

The comparison covers supervised execution and owned output writers.
Setup failures, a missing injection and unexpected fixture timeouts are
`infrastructure-error`. No claim covers a hard kill or the durability of
bytes after a failed flush.

At `93f6937b`, the smallest flush example was an interrupt during reset,
successful destroy and a rejected flush of `run_finished`. The summary
contained 130, but the CLI returned 2. Adding an archive restored 130.
The shell used to copy the machine policy only on normal loop return.
It now records the policy after each accepted transition, before any
of its effects can fail.

Both Quint and Lean rejected the previous policy on this example. The
17 Quint scenarios include 84 combinations of request ordering, delivery
and archive settlement, plus six pairs of cleanup observations. The
separate two-worker simulation sampled 5,000 traces up to 24 steps with
seed 1172. The broken observer still violated the invariant.

Lean proves the handoff properties for arbitrary lists of later evidence
and proves that the first cleanup visit determines whether removal can
start. The proofs use induction without a search depth limit. With the
20-second and 2 GiB guard on each command, the model build took 1.34 s
and the generator build took 2.89 s. Peak sampled RSS was 788,400 KiB.
Sensitivity, generation and corpus freshness checks all passed.

Run the [formal checks](#formal-checks), then run this Unix replay.

```sh
cargo test --locked -p hoimin-cli --lib -- final_delivery_matches_lean
```

The generated cases found ten status mismatches before the change.
All five injected failures returned 2 for both destroy outcomes when
cancellation was accepted and no archive was requested. All 48 cases
now match. A separate signal test used the public writer interface with
`run` and `verify`, both archive choices, both destroy outcomes and
successful or rejected record flush. All 16 runs exited 130. All eight
rejections retained the error in `run.finalization.failed`.

### Repeated design review

Use the same eight questions for each pass. Check each module's purpose,
interface cost, change isolation, interface comments, review evidence,
ownership of decisions, discoverability and continuing design investment.
Compare the failed questions and the concrete counterexamples as well as
the score. Stop if a recommendation reverses a previous one without new
evidence. A stable assessment requires a second pass over the same scope
and no remaining change with a demonstrated reduction in complexity.

At `1a7ecefd`, six questions passed (7.5/10). The lease interface made
the caller translate a boolean into a command and a diagnostic. Tests
for all three phases classified receipts through the destroy projection.
Exit evidence also depended on the caller finishing every machine
observation before reporting any other failure.

| Premise | Representation | Observation |
| --- | --- | --- |
| New or reusable lease with either origin | Phase selected by lease history | `internal-fixture` obtains a real reservation and checks command and diagnostic against distinct configured programs |
| Complete, timed-out or failed output for any termination | Hook evidence and acceptance | `internal-fixture` observes setup admission or destroy classification after combining process and output evidence |
| Arbitrary exit values | Integer and completion flag | `model-only` proves acceptance exactly on complete exit zero |
| Subsequent machine observation around archive and close failures | Machine policy and independent evidence | `internal-fixture` checks retained details and both exit projections on either side of a repeated observation |
| Interleaved reads of two normalized paths | Three observations each of the parsed project and seed, each with two byte versions | `internal-fixture` compares the first error and the complete sorted fingerprints against 64 Lean rows in `environment-inputs.jsonl` |
| Arbitrary read histories | Equality of digests for one path | `model-only` proves a differing read survives every suffix. Edits between observations are outside the model. |

These checks exclude service readiness and OS process scheduling. Missing
fixtures or malformed observations are `infrastructure-error`.

| Pass | Score | Remaining design work |
| --- | --- | --- |
| Initial | 6/8 | #2 exposed command selection and #3 required a specific observation order. |
| After reservations | 7/8 | #3 still allowed a machine refresh to discard a close failure. |
| After separating exit evidence | 7/8 | #3 now surfaced in preparation. Two aliases could hide conflicting reads of the same file. |
| After input consistency checks | 8/8 | A review from the calling code found no further decision that a caller had to duplicate. |
| Recheck from the operating guide | 8/8 | Changing the service, forcing reset failure and interrupting a run confirmed the same boundaries. |

The two 7/8 results describe different counterexamples. No change reversed
an earlier decision. The last two passes used the same scope from selection
through final delivery. The investment score uses repeated design reviews,
proofs and regression tests as evidence of ongoing work. The fraction of
engineering time spent on design was not measured.

**Interface review.** The configuration reader owns table selection and
the bytes it parsed. The resolver owns normalized file identity. A pool
reservation binds the command, ID and diagnostic. The process supervisor
establishes quiescence. The shell combines the latest machine decision
with its own independent observations. These contracts explain how to
change a hook, a process backend or an output destination without moving
policy into their callers. The interface comments and the
[operating guide](../../../user/guides/usage.md#tests-that-use-a-database-or-queue)
give the entry points for each decision.

**Counterexamples.** The 108 hook cases now check distinct programs and
phase codes. All 160 finalization observations agree with Lean. Before the
change, 48 disagreed when the fixture repeated a machine observation.
This is an internal ordering test. The public signal replay separately
confirmed exit 130 in all 16 combinations. Eight of the 16 input histories
were incorrectly accepted before repair. Two restored the parsed project
after a conflicting read. Six changed a seed selected through aliases.
All 16 now agree. Lean proves that a disagreement persists for arbitrary
later reads. The guarded build took 7.02 s and peaked at 773,456 KiB.

**Operational review.** SQLite and PostgreSQL 18.7 both produced one kill
and one survivor in serial and parallel execution. Both rejected reset
failure before running the mutant. Paired disposal diagnostics matched in
ten SQLite cases and one PostgreSQL case. A project can change service
provisioning while retaining the same command contract. This still relies
on a faithful seed, isolated connection routing and project-side recovery
after a crash.
