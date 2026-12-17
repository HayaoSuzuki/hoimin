# Database isolation decision (#1268)

## Design questions and recommended decisions

**Round 1. What is the unit of isolation?** A test command owns its mutable
state until all writers stop. Reusing a worker does not confer permission to
reuse dirty state. Test this with a disposable SQLite row, two workers and
two mutations. Separate concurrent overwrite from serial residue. Compare
candidate IDs and observations, not completion order or just the score.

**Round 2. Who restores it?** For a closed database file, use the existing
pristine workspace copy and reset. For a service outside the workspace, give
each invocation a fresh owner and preallocate one seeded namespace for the
baseline and one per selected candidate before verification. This trades
space for eliminating in-command provisioning and reset. A single baseline
is sufficient only under equivalent initial states, configuration and test
semantics. Prove isolation under these premises and exercise both strategies.

**Round 3. What if a transition fails?** Reject partial provisioning before
dispatch. Require successful reset before reuse even after timeout. Quarantine
on failure. On cancellation stop scheduling, drain before destruction and
report cleanup failures separately. A normal nonzero exit cannot identify
setup failure. Keep that limitation visible even for the recommended design.

**Round 4. What should hoimin own?** Evaluate the guide against those gates.
A worker number would simplify naming but cannot enforce freshness. Hooks
would need independent failure classification, deadlines, cancellation,
recovery, session compatibility and cleanup ownership. Revisit them if
neither copying nor provisioning ahead of time fits the resource budget.

## Design review

A per-worker wrapper with lazy setup scores 5/8 (6.25/10). It leaks lifecycle
ordering into tests, makes callers distinguish ambiguous exits, and hides
the boundary between cancellation and disposal. Move preparation before
execution, use immutable inputs and document the ownership boundary.
The proposed design scores 8/8 (10/10) on the design checklist. Each owner
has one purpose. The test opens one path. Provisioning can change behind that
path. The interface specifies seed and lifetime. Review checks the cost of
adding hooks. Each owner hides its own recovery policy. The guide identifies
both owners. The investigation explicitly budgets design and verification
before changing the interface. This score evaluates complexity, not evidence
of correctness.

## Correspondence and scope

| Premise or observation | Model | Public exercise and evidence | Mode |
| --- | --- | --- | --- |
| Baseline and serial reuse | Seed, writer, readback | One worker, same root, SQLite row before and after commit | strict |
| Overlapping commands | Overwrite between write and read | Two roots, ordered commits and readback via barriers | strict |
| Independent fresh resources | Private cells | Copied database or preallocated files, same IDs and statuses | strict |
| Interrupted dirty writer | Timeout, reset, next start | One worker, committed row, CLI timeout, next row | strict |
| Nonzero setup exit | Raw observation | Wrapper exits before testing, JSONL status | strict |
| Provision/reset failure, cancellation, disposal | Stop, no reuse, cleanup result | Abstract ownership protocol, no injected OS faults | model-only |

The CLI supplies the root and identities in `shell.rs` (`HOIMIN_WORKER_ROOT`,
`HOIMIN_RUN_ID`, `HOIMIN_MUTANT_ID`). The machine in
`crates/hoimin-core/src/machine.rs` gates reuse on `ResetWorker`. Workspace
reset owns files, not service state. `report.rs` classifies termination and
output collection, without interpreting stderr. The exercise uses no session.
Infrastructure errors (missing evidence, unexpected exit, broken barrier or
unplanned timeout) invalidate an experiment. No internal fixtures are needed.

Quint models shared memory. Each worker has a phase and the database records
the last committed writer. A command samples the seed, writes, then reads.
These operations may interleave. Baseline restoration precedes mutant dispatch.
Timeout ends a writer without undoing its commit. Time is abstract. Service
equivalence, complete writer drain, unique ownership across invocations and
deterministic tests are assumptions. No remote rollback, Docker, resource
enforcement, or proof of SQLite or Rust internals is implied.

## Experiment and decision

Use the [operating guide](../../../user/guides/usage.md#tests-that-use-a-database-or-queue).
For these cases the guide and existing IDs suffice. Keep provisioning in
the project. Adding a Compose file argument would leave seed selection,
routing, writer drain, failure reporting and recovery unspecified. Compose
can own an entire disposable invocation, but two workers can still share
one table on the same server. If the cost of fresh copies prevents this
approach, the next design question is a separate infrastructure failure
channel and worker quarantine for managed pools.

Run the following from the repository root with Python 3.14, the repository
Rust toolchain and the development dependencies. The probe opts into the
portable best-effort memory policy. The second replay additionally requires
Docker Compose and a PostgreSQL 18 image. Only SQLite runs in CI.

```sh
cargo build --locked -p hoimin-cli --bin hoimin
python tests/fixtures/database_isolation/replay.py target/debug/hoimin
python tests/fixtures/database_isolation/replay.py target/debug/hoimin --postgres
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

## Formal checks

After installing the pinned tools, reproduce the model checks from the
repository root. Use the same resource guard as CI for Lean.

```sh
(
  cd formal/quint
  q=node_modules/.bin/quint
  "$q" typecheck database_isolation.qnt
  "$q" test database_isolation_test.qnt --backend=typescript
  "$q" run database_isolation.qnt --backend=typescript --seed=1172 \
    --max-steps=24 --max-samples=5000 --invariant=Safety --verbosity=2 \
    --witnesses started overlap interrupted quarantined cancelling released detected
)
python -c 'from tools.verify_quint import MODELS, verify; n=len(MODELS); i=next(i for i,m in enumerate(MODELS,1) if m.main=="database_isolation"); verify(update=False,simulate_only=True,shard=(i,n))'
(
  cd formal/HoiminOracle
  check_isolation() {
    python tools/lean_resource_guard.py --timeout-seconds 20 --rss-limit-mib 2048 \
      --sample-ms 200 --stats "${TMPDIR:-/tmp}/database-isolation-lean.json" -- "$@"
  }
  check_isolation lake build generate_database_isolation
  check_isolation lake exe generate_database_isolation -- --sensitivity
  check_isolation lake exe generate_database_isolation -- --check corpus/database-isolation.jsonl
)
```

Quint passed 10 scenarios and sampled 5,000 traces through at most 24 steps.
The seven observations above occurred in 1,255, 43, 24, 260, 704, 5,000
and 23 traces respectively. The CI control `skipBaselineResetStep`
violated Safety. Other controls expose peer overwrite and stale state
after timeout. This is simulation, without an exhaustive TLC claim.

Lean enumerated enabled local prefixes for eight events (three starts,
finish, timeout, restore, fail, cancel). Counts at depths 0 through 4 were
1, 5, 16, 38 and 94, for 153 transitions including duplicates. The guarded
depth-4 sensitivity run took 236 ms with sampled peak RSS 4,832 KiB.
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
