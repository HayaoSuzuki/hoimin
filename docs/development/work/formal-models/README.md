# Changing a model without changing its evidence

[Issue #1290](https://github.com/HayaoSuzuki/hoimin/issues/1290) followed
[the supervisor work](https://github.com/HayaoSuzuki/hoimin/pull/1289).
This review compares the models and replay tests at `0bf9413f` with the changes
through `8c63daa7`. The first question for a change is which observation would
distinguish the new rule from the old one.

## Where to make a change

The [Lake project](../../../../formal/HoiminOracle/lakefile.toml) separates
[HoiminOracle](../../../../formal/HoiminOracle/HoiminOracle.lean) and
[ReleaseOracle](../../../../formal/HoiminOracle/ReleaseOracle.lean).
The [Quint registry](../../../../tools/verify_quint.py) lists the entry points,
schedules and negative controls. The tables group those entry points by the
decision a maintainer needs to change. Names are representative. The
[verification catalog](../../../../formal/quint/README.md) gives the individual
model-to-implementation mappings.

### Hoimin

| Decision and inputs | Models and implementation checks | Review decision |
| --- | --- | --- |
| Which Python files, locations and edits qualify for analysis | `BoundedFileDiscoveryModel`, `SourceCoordinatesModel`, `Checks/` for operators, `ordered_discovery` and `analysis_spool`. Check Lean examples, discovery and analyzer fixtures. | Keep byte positions and decoded source locations distinct. A queue can preserve order while carrying a wrong span. |
| Whether another worker can start under the clock, disk and worker limits | `BudgetModel`, `DiskGuardModel`, `TimeoutLimitModel`, `workers`, `disk_observation`. Run `lean_budget_oracle`, `quint_workers` and `quint_disk_observation` in hoimin-core. | Keep the observed sample separate from a later reservation. Sharing admission arithmetic with the Rust checks could conceal a boundary error. |
| Which work survives stop, completion and resume | `Model`, `ShutdownModel`, `SessionModel`, `session_selection` and `session_ownership` use pending effects and persisted identities. Run `lean_oracle`, `quint_stop`, `lean_session_oracle` and `quint_session`. | Keep durable receipts separate from in-memory acknowledgements so a crash between them is observable. |
| Whether to accept a progress record, stored report or publication | `ProgressInputModel`, `ReportSequenceModel`, `report_payload_shape` and `report_publication` use decoded bytes and ordered records. Run `lean_progress_input_oracle`, `lean_report_sequence_oracle` and `quint_report`. | Keep syntax, sequence and delivery checks separate. A valid record can arrive out of order. |
| When the OS has released a process and its output | `ProcessOutputModel`, `ProcessRootWaitModel`, `cgroup_*`, `windows_*` and `process_*`. Run process fixtures and the platform-specific jobs. | Preserve the independent wait, reap and pipe evidence. Platform handles and deadlines have different lifetimes. |
| Which root can be deleted and what a retry owns | `CleanupCapabilityModel`, `managed_root_lease` and `janitor_*` consume marker, identity, lease and cursor observations. See the [janitor replay inventory](../../../../formal/quint/README.md#startup-janitor-verification-inventory). | Keep identity checks at the filesystem boundary. A matching path can refer to a replacement. |
| What a reduction trial may publish | `ReduceTrial*` and `ReduceFinal*`, `reduce_trial_certification` and `reduce_final_publication` use budget, artifact bytes and write receipts. Check the reduce corpus and CLI fault fixtures. | Preserve separate trial and final failure paths. Only the final path owns rollback of public output. |
| When a managed environment may be reused or destroyed | `DatabaseIsolation*`, `ManagedEnvironment*` and `Environment*` consume worker, supervision and cleanup evidence. See [ten models and their replays](../database-isolation/README.md#formal-checks). | **Changed.** Separate per-ID decisions, delivery and final status. Share replay inputs across the ten models. |

### Build and distribution

| Decision and inputs | Models and implementation checks | Review decision |
| --- | --- | --- |
| Whether the revision, version and tag identify a release | `ReleaseAncestryModel`, `ReleaseVersionWriteModel`, `release_tag_reservation` and `release_version_transaction`. Run version write and tag push oracle tests. | Keep repository ancestry and the remote reservation distinct. A concurrent tag claim can invalidate a correct local choice. |
| When a standalone build may install wheels | `ReleasePackageModel`, `ReleaseWheelStageModel` and `release_wheel_stage` use archive receipts, glob order and two source observations. Replay package, staging and recovery cases. | **Changed.** Centralize the archive decision and retry baseline. Derive failure expectations independently. |
| Whether a staged directory and manifest can be handed off | `ReleaseStagedAssemblyModel`, `ReleaseRecoveryITF`, `release_assembly_recovery`, `release_checksum` and `release_manifest_write` use file identities, leases and durable receipts. Run artifact handoff, checksum and manifest write fixtures. | Keep recovery's own trace reader. It interprets recovery events and ownership across attempts. The environment reader infers commands from snapshots. |
| Which smoke results, SBOMs and attestations bind to those files | `SmokeReportWireModel` imports Hoimin's report shape, its CLI imports the sequence model. `Sbom*` and `ReleaseAttestationModel` bind dependency and build evidence. Run smoke, SBOM and attestation oracles. | Keep the smoke dependency one-way. A well-formed report alone cannot establish which build produced it. |
| Which release assets can be dispatched or published | `GitHubReleasePublicationModel`, `ReleaseDispatchModel`, `github_release_publication` and `release_dispatch` use draft, asset and run identity. Replay GitHub publication and dispatch fixtures. | Preserve the re-read before publication. A draft's asset can change after inspection. |
| Which wheels can be prepared, uploaded and observed on PyPI | `WheelValidationModel`, `PyPIWheelPreparationModel`, `pypi_directory_publication` and `pypi_index_verification` use manifest bindings, staged bytes and index responses. Run the PyPI preparation, handoff, transport and propagation oracles. | Keep local preparation and remote observations independent. Upload acceptance can precede index visibility. |

## What a rule change touches

### Destroy after a deadline

The [single-ID model](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentDisposalModel.lean)
accepts an offer only with quiescence and budget (`admission`). Once registered,
only a pre-spawn deadline restores the command (`retry_requires_cutoff`).
A rejected command and a returned command can both have zero launches.
`accounting` and `at_most_once` count actual child starts over arbitrary input
lists. A single induction now proves stability for terminal, lost and rejected
states.

For a change to grant eligibility, start with
[`Batch.submit_iff`](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentDisposalBatch.lean).
The owner must be ready, the pool quiet and funded, no registration busy
and at least one ID pending. Check `return_iff_cutoff` and `at_most_one_launch`
if the change affects ownership. The
[delivery proof](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentDisposalDelivery.lean)
needs only a payload and an acknowledgement. The
[resolution proof](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentDisposalResolution.lean)
uses the response and stop evidence. Neither needs a worker registry.

[Quint](../../../../formal/quint/environment_disposal.qnt) schedules two workers.
Normal scenarios now call `register` without choosing values for fault switches.
The [tests](../../../../formal/quint/environment_disposal_test.qnt) bypass one
condition at a time. `grantSafety` checks the owner and evidence,
`balance` accounts for cutoffs, `launchSafety` bounds child starts and
`receiptSafety` checks snapshots. Check `partialRetryStep` in
[Lean replay](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentDisposalITF.lean)
and the related `held_cutoff` case in the
[Rust fixture](../../../../crates/hoimin-cli/src/process/environment/tests/disposal.rs).
A change to which acknowledgement releases a batch starts in `Delivery` and
[the report checks](../../../../formal/quint/environment_disposal_report.qnt).

### Change a search limit

Previously `environment_interruption` repeated its two limits in the runner,
Lean adapter and reproduction commands. Set the appropriate limit once in
the model registration. Regenerate its [index](../../../../formal/quint/traces/environment_interruption.json)
and inspect the ITF diff. The scheduled limit remains 19 transitions and
the sampled limit remains 25. Depth excludes the initial state. A model's
own bound on legal work remains an independent assertion.

* [Python](../../../../tools/verify_quint.py) checks file contents against seeded
  Quint runs, then records the checked filenames and limits by group.
* [Lean](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentTrace.lean)
  checks contiguous sample numbers, named paths and exact membership. It
  reconstructs each successor. A trace shorter than its limit must have
  reached a terminal state. Scheduled paths must also match the independent
  event sequence.
* [Rust](../../../../crates/hoimin-cli/tests/support/environment_histories.rs)
  checks the inventory and lengths for seven model families. The supervisor
  and [shell selection](../../../../crates/hoimin-cli/src/shell/tests/selection_trace.rs)
  fixtures drive every trace in their families. Other fixtures select the
  schedules their barriers can reproduce.

A new scenario still needs a Lean path and a decision about implementation
coverage. Each indexed model owns the entire `<prefix>_` filename range
in `traces/`. Move backups elsewhere before running the checks.

Keep `requests`, `active` and `sample` separate in the
[supervisor](../../../../formal/quint/environment_supervisor.qnt). A request can
return while supervision continues. Release after the read changes `active`
and leaves `sample` unchanged. The [saved counterexample](../../../../formal/quint/counterexamples/environment_supervisor_requestsOnlyStep.itf.json)
exercises the risk of counting requests alone.

### Archive failure and wheel retry

In [Lean](../../../../formal/HoiminOracle/ReleaseOracle/ReleaseWheelStageModel.lean),
`afterArchive` replaces two outcome matches. A new archive rejection policy
has one place to gate staging. The archive projection now holds by `rfl`.
The proof of `successful_retry_copies_current_input` uses its original
`archiveOK` premise directly. The verified transfer still distinguishes the
approved observation from the bytes actually read.

In [Quint](../../../../formal/quint/release_wheel_stage.qnt), `startAttempt`
captures the file baseline and resets scan progress for both entry paths.
`archiveSafety`, `orderSafety` and `publicationSafety` check separate promises.
`explainsFailure` uses the fault and prior destination. Re-running `stage` to
judge its own error could accept a wrong diagnosis. The
[equivalence test](../../../../formal/quint/release_wheel_stage_test.qnt)
compares the two judgments across 22 configurations, four wheels, four prior
file examples and five possible errors. The [Python fixture](../../../../tests/test_release_wheel_stage_oracle.py)
changes real source bytes and checks the visible outputs after failure and retry.

## Evidence

These checks cover the affected slice. The Lean theorems describe the models.
Rust and Python separately exercise implementation behavior. Quint used
seed 1172 and the TypeScript backend. The local runs used simulation and
directed tests. The wheel model's TLC job remains a separate CI check.

| Check | Result against `0bf9413f` |
| --- | --- |
| Lean 4.37.1 | Built 141 modules including the affected clients and their imports. All 45 original disposal and 22 wheel theorem types and axiom lists matched. Six generators reproduced their corpora and sensitivity checks. |
| Environment traces | Lean replayed 116 histories with 1,748 transitions. The 40 samples and 76 scheduled histories were byte-identical. A missing file, another valid schedule under the same name, a duplicate index entry and a reduced bound in either group all failed on a temporary copy. |
| Quint tests and mutants | All 329 original tests passed again. `failureClassificationTest` brings the total to 330. Each of the 11 registered simulation mutants still violated `Safety`. The saved supervisor counterexample was unchanged. |
| Environment simulation | All 13 runs, 85,000 samples in total, preserved the 124 witness counts and trace length statistics. No invariant failed. Four observations had zero hits in their random runs on both versions. The directed tests reach `complete` via `gapStep`, `staleReset` via `lostResetStep`, `saturated` via `betweenStep` and `longest` via `longestStep`. |
| Wheel simulation | All 14 saved histories (206 transitions) matched. The 5,000-sample run preserved the seeded trace and length statistics. Both revisions passed 105 directed pairs from the 15 initial choices and seven retry choices. Successful first attempts stay done. |
| Implementation | 107 CLI tests passed. The 12 ignored entries are child processes or drivers invoked by fixtures. The three release oracle suites passed 177 tests, including changed bytes, direct copy, archive failure and retry. No ITF file or Lean corpus changed. |

## Reproduce the comparison

Use the repository's Python environment and pinned tools. Run commands from
the repository root. The [formal checks](../database-isolation/README.md#formal-checks)
include the 13 witness runs and the environment generator flags. The following
runs the registered checks for this slice. To refresh a reviewed change, select
only its model and change `update` to `True`. Inspect the diff and run again
with `False`.

```sh
python - <<'PY'
import subprocess
from tools.verify_quint import FORMAL, MODELS, QUINT, verify
for index, model in enumerate(MODELS, 1):
    if model.replay_index or model.prefix == "release_wheel_stage":
        verify(update=False, simulate_only=True, shard=(index, len(MODELS)))
    if model.prefix == "release_wheel_stage":
        subprocess.run([QUINT, "run", FORMAL / model.source, f"--main={model.main}",
                        "--backend=typescript", "--seed=1172", "--step=step",
                        "--max-samples=5000", f"--max-steps={model.sample_steps}",
                        "--invariant=Safety", "--verbosity=2"], check=True)
PY
```

For the additional wheel comparison, generate a temporary test for each
pair of choices in the two revisions. Each attempt needs at most one
archive step and three copy steps.

```sh
python - <<'PY'
import itertools, re, subprocess, tempfile
from pathlib import Path

quint = Path("formal/quint/node_modules/.bin/quint").resolve()
source = Path("formal/quint/release_wheel_stage.qnt")
for revision in ["0bf9413f", "HEAD"]:
    spec = subprocess.check_output(["git", "show", f"{revision}:{source}"], text=True)
    def choices(name):
        group = re.search(rf"pure val {name} = Set\((.*?)\)", spec, re.S)
        return re.findall(r"\w+", group[1])
    pairs = list(itertools.product(choices("cases"), choices("retries")))
    assert len(pairs) == 105
    tests = ['''module WheelMatrix {
import ReleaseWheelStage.* from "./release_wheel_stage"
action finishAttempt = 4.reps(_ => advance(false).expect(Safety))
action pair(first: Scenario, second: Scenario): bool =
  init.expect(Safety).then(begin(first)).expect(Safety).then(finishAttempt).expect(s.phase == Done)
    .then(if (canRetry) restart(second) else s' = s).expect(Safety)
    .then(finishAttempt).expect(s.phase == Done and not(canRetry) and Safety)
''']
    tests.extend(f"run pair{a}{b}Test = pair({a}, {b})" for a, b in pairs)
    with tempfile.TemporaryDirectory() as d:
        (Path(d) / source.name).write_text(spec)
        (Path(d) / "matrix.qnt").write_text("\n".join(tests + ["}"]))
        subprocess.run([quint, "test", "matrix.qnt", "--main=WheelMatrix",
                        "--backend=typescript", "--seed=1172", "--max-samples=250"],
                       cwd=d, check=True)
PY
```

Build each Lean import before its clients under the CI guard. This block
selects the affected modules through the executable roots in `lakefile.toml`.
It also includes four standalone clients of the registry proofs.

```sh
(
  cd formal/HoiminOracle
  python - <<'PY'
from pathlib import Path
import subprocess, sys, tempfile, tomllib

targets = ["database_isolation", "managed_environment", "environment_disposal",
           "release_package", "release_wheel_stage", "pypi_wheel_preparation"]
roots = {x["name"]: x["root"] for x in tomllib.loads(Path("lakefile.toml").read_text())["lean_exe"]}
built = set()

def lake(*args):
    with tempfile.TemporaryDirectory() as d:
        subprocess.run([sys.executable, "tools/lean_resource_guard.py",
                        "--timeout-seconds", "20", "--rss-limit-mib", "2048",
                        "--sample-ms", "150", "--stats", f"{d}/stats.json",
                        "--", "lake", *args], check=True)

def build(name):
    if name in built:
        return
    built.add(name)
    for line in Path(*name.split(".")).with_suffix(".lean").read_text().splitlines():
        if line.startswith(("import HoiminOracle.", "import ReleaseOracle.")):
            build(line.split()[1])
    lake("build", f"+{name}:o")

for name in ["EnvironmentOrphanLiveness", "EnvironmentOrphanRegistration",
             "ManagedEnvironmentDispatch", "ManagedEnvironmentQuiescence"]:
    build("HoiminOracle." + name)
for target in targets:
    gen = "generate_" + target
    build(roots[gen])
    lake("build", gen)
    lake("exe", gen, "--", "--check", "corpus/" + target.replace("_", "-") + ".jsonl")
    lake("exe", gen, "--", "--sensitivity")
    if roots[gen].startswith("HoiminOracle."):
        lake("exe", gen, "--", "--check-quint", "../quint/traces")
for part in ["inputs", "selection", "admission", "binding", "routing", "sparse"]:
    lake("exe", "generate_managed_environment", "--", "--check-" + part,
         f"corpus/environment-{part}.jsonl")
lake("exe", "generate_environment_disposal", "--", "--check-completion",
     "corpus/environment-completion.jsonl")
lake("exe", "generate_release_wheel_stage", "--", "--check-recovery",
     "corpus/release-wheel-recovery.jsonl")
lake("exe", "generate_pypi_wheel_preparation", "--", "--check-publication",
     "corpus/pypi-directory-publication.jsonl")
PY
)
```

For the signature check, list the public `theorem` declarations in the base
versions of `EnvironmentDisposalModel` and `ReleaseWheelStageModel`. Use the
same fully qualified names at both revisions. Import the two models and,
after the split, `HoiminOracle.EnvironmentDisposalResolution`. Set
`set_option pp.fullNames true` and compare `#check @name` and `#print axioms name`
for every entry with `lake env lean -j1 -DElab.async=false` under the same
guard. Compare the definitions and negative controls as well. Identical
signatures alone cannot detect a weaker definition.

```sh
python -m pytest -q tests/test_verify_quint.py tests/test_ci_workflow.py \
  tests/test_release_package_oracle.py tests/test_release_wheel_stage_oracle.py \
  tests/test_pypi_wheel_preparation_oracle.py
cargo test --locked -q -p hoimin-cli --lib -- process::environment::tests \
  shell::finalization fingerprint_inputs::tests shell::tests::shell_drain \
  shell::tests::dispatch_registration shell::tests::cancellation_gate \
  shell::tests::selection_trace::selection_traces_match_real_reservations \
  process::tests::output_join_evidence_matches_lean process::blocking::tests \
  process::drain_accounting --test-threads=4
git diff --exit-code 0bf9413f -- '*.itf.json' formal/HoiminOracle/corpus
```
