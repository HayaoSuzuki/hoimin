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
