/- Capture begins after a successful read of a regular Cargo.lock. Commands
   operate on a private workspace; only the result is eligible for publication. -/
namespace ReleaseOracle.SbomCapture

inductive Lock | original | changed | missing | prefix | capture
  deriving DecidableEq, Repr

inductive Sidecar | missing | file | blocked | prefix | capture
  deriving DecidableEq, Repr

structure Cleanup where
  ok : Bool
  files : List Sidecar
  deriving DecidableEq, Repr

/-- A failure aborts the unlink loop and leaves the current and following
    paths in their observed states. -/
def clean : List Sidecar → Cleanup
  | [] => ⟨true, []⟩
  | .blocked :: rest => ⟨false, .blocked :: rest⟩
  | _ :: rest =>
    let next := clean rest
    ⟨next.ok, .missing :: next.files⟩

theorem clean_success (files : List Sidecar) (ok : (clean files).ok = true) :
    (clean files).files = List.replicate files.length .missing := by
  induction files with
  | nil => rfl
  | cons entry rest ih =>
    cases entry <;> simp_all [clean, List.replicate_succ]

inductive Body | complete | wrongVersion | cargoFailure | missingBom | badBom | rustcFailure
  deriving DecidableEq, Repr

inductive Outcome
  | aliasRejected | precleanFailed | inspectFailed
  | bodyFailed (failure : Body) | changedLock | mkdirFailed | writeFailed | success
  deriving DecidableEq, Repr

/-- Classification by the file receiving the write, including path aliases. -/
inductive Destination | separate | lock | sidecar (index : Nat)
  deriving DecidableEq, Repr

inductive Write
  | mkdirFailed | failed | truncated | prefixWritten | stagedWithoutSuccess
  | replaceFailed | writtenWithoutSuccess | written
  deriving DecidableEq, Repr

inductive Output | previous | prefix | capture
  deriving DecidableEq, Repr

structure Attempt where
  stale : List Sidecar
  body : Body := .complete
  lock : Lock := .original
  generated : List Sidecar
  inspectOK : Bool := true
  destination : Destination := .separate
  write : Write := .written

structure Observation where
  result : Outcome
  lock : Lock
  sidecars : List Sidecar
  /-- The public output after the attempt, relative to its previous contents. -/
  output : Output
  deriving DecidableEq, Repr

def finish (files : List Sidecar) (write : Write) : Observation :=
  let (result, output) := match write with
    | .mkdirFailed => (Outcome.mkdirFailed, Output.previous)
    | .writtenWithoutSuccess => (.writeFailed, .capture)
    | .written => (.success, .capture)
    | _ => (.writeFailed, .previous)
  ⟨result, .original, files, output⟩

/-- Negative control for publishing directly to a managed file. -/
def uncheckedFinish (files : List Sidecar) (destination : Destination) : Observation :=
  match destination with
  | .lock => ⟨.success, .capture, files, .capture⟩
  | .sidecar i => ⟨.success, .original, files.set i .capture, .capture⟩
  | .separate => finish files .written

def afterBody (attempt : Attempt) (sidecars : List Sidecar) : Observation :=
  if attempt.body != .complete then ⟨.bodyFailed attempt.body, .original, sidecars, .previous⟩
  else if !attempt.inspectOK then ⟨.inspectFailed, .original, sidecars, .previous⟩
  else if attempt.lock != .original then ⟨.changedLock, .original, sidecars, .previous⟩
  else finish sidecars attempt.write

def capture (attempt : Attempt) : Observation :=
  if attempt.destination != .separate then ⟨.aliasRejected, .original, attempt.stale, .previous⟩
  else
    let cleaned := clean attempt.stale
    if !cleaned.ok then ⟨.precleanFailed, .original, cleaned.files, .previous⟩
    else afterBody attempt cleaned.files

theorem cargo_failure_survives_workspace_cleanup (attempt : Attempt)
    (separate : attempt.destination = .separate)
    (started : (clean attempt.stale).ok = true)
    (failed : attempt.body ≠ .complete) :
    capture attempt = ⟨.bodyFailed attempt.body, .original,
      List.replicate attempt.stale.length .missing, .previous⟩ := by
  simp [capture, afterBody, separate, started, failed, clean_success _ started]

theorem success_separate_keeps_lock_and_clears_sidecars (attempt : Attempt)
    (separate : attempt.destination = .separate) (success : (capture attempt).result = .success) :
    capture attempt = ⟨.success, .original, List.replicate attempt.stale.length .missing, .capture⟩ := by
  by_cases started : (clean attempt.stale).ok
  · have cleared := clean_success _ started
    by_cases completed : attempt.body = .complete
    · cases inspected : attempt.inspectOK <;> cases staged : attempt.lock <;>
        cases written : attempt.write <;>
        simp_all [capture, afterBody, finish]
    · simp [capture, separate, started, completed, afterBody] at success
  · simp [capture, separate, started] at success

-- The generator writes one sidecar each for the CLI, core and Python analysis.
def memberCount : Nat := 3

def aliasAttempt (destination : Destination) : Attempt :=
  { stale := List.replicate memberCount .file, generated := List.replicate memberCount .file, destination := destination }

theorem managed_destination_rejected_before_preclean (attempt : Attempt)
    (managed : attempt.destination ≠ .separate) :
    capture attempt = ⟨.aliasRejected, .original, attempt.stale, .previous⟩ := by
  simp [capture, managed]

theorem prefix_draft_preserves_output (files : List Sidecar) :
    finish files .prefixWritten = ⟨.writeFailed, .original, files, .previous⟩ := by rfl

theorem failed_replacement_preserves_output (files : List Sidecar) :
    finish files .replaceFailed = ⟨.writeFailed, .original, files, .previous⟩ := by rfl

theorem unchecked_output_can_overwrite_lock :
    uncheckedFinish (List.replicate memberCount .missing) .lock =
      ⟨.success, .capture, List.replicate memberCount .missing, .capture⟩ := by decide

theorem unchecked_output_can_recreate_sidecar :
    uncheckedFinish (List.replicate memberCount .missing) (.sidecar 0) =
      ⟨.success, .original, [.capture, .missing, .missing], .capture⟩ := by decide

namespace Recovery

inductive Published | absent | previous | complete
  deriving DecidableEq, Repr

inductive Draft | absent | marked | prefix | complete | foreign
  deriving DecidableEq, Repr

inductive Cut | duringWrite | beforeReplace | afterReplace
  deriving DecidableEq, Repr

structure State where
  publicOutput : Published
  draft : Draft
  deriving DecidableEq, Repr

def claim (state : State) : Option State :=
  if state.draft = .foreign then none else some { state with draft := .marked }

def write (state : State) (complete : Bool) : State :=
  { state with draft := if complete then .complete else .prefix }

def replace (state : State) : Option State :=
  if state.draft = .complete then some { state with publicOutput := .complete, draft := .marked }
  else none

def interrupted (before : Published) (cut : Cut) : State :=
  let started : State := ⟨before, .marked⟩
  match cut with
  | .duringWrite => write started false
  | .beforeReplace => write started true
  | .afterReplace => (replace (write started true)).getD started

def retry (state : State) : Option State := do
  let stage ← claim state
  let published ← replace (write stage true)
  return { published with draft := .absent }

theorem before_replacement_keeps_previous_output (before : Published) :
    (interrupted before .duringWrite).publicOutput = before ∧
    (interrupted before .beforeReplace).publicOutput = before := by
  exact ⟨rfl, rfl⟩

theorem after_replacement_keeps_complete_output (before : Published) :
    (interrupted before .afterReplace).publicOutput = .complete := by rfl

theorem prefix_draft_cannot_replace (before : Published) :
    replace ⟨before, .prefix⟩ = none := by rfl

theorem retry_cleans_interrupted_stage (before : Published) (cut : Cut) :
    retry (interrupted before cut) = some ⟨.complete, .absent⟩ := by
  cases cut <;> rfl

theorem refuse_foreign_stage (before : Published) :
    retry ⟨before, .foreign⟩ = none := by rfl

end Recovery

namespace LockRecovery

inductive Live | original | changed | missing | stamped
  deriving DecidableEq, Repr

inductive Snapshot | absent | prefix | committed
  deriving DecidableEq, Repr

inductive Draft | absent | prefix | complete
  deriving DecidableEq, Repr

inductive Cut
  | duringSnapshot | duringCargoChange | duringCargoDelete
  | duringRestore | beforeReplace | afterReplace
  deriving DecidableEq, Repr

structure State where
  live : Live := .original
  snapshot : Snapshot := .absent
  draft : Draft := .absent
  deriving DecidableEq, Repr

def applyRestore (state : State) : Option State :=
  if state.snapshot = .committed ∧ state.draft = .complete then
    some { state with live := .original, draft := .absent }
  else none

def interrupted : Cut → State
  | .duringSnapshot => { snapshot := .prefix }
  | .duringCargoChange => { live := .changed, snapshot := .committed }
  | .duringCargoDelete => { live := .missing, snapshot := .committed }
  | .duringRestore => { live := .changed, snapshot := .committed, draft := .prefix }
  | .beforeReplace => { live := .changed, snapshot := .committed, draft := .complete }
  | .afterReplace =>
    (applyRestore { live := .changed, snapshot := .committed, draft := .complete }).getD {}

def recover (state : State) : Option State :=
  if state.live = .original then some {}
  else do
    let restored ← applyRestore { state with draft := .complete }
    return { restored with snapshot := .absent }

def stampAfterRecovery (state : State) : Option State :=
  (recover state).map fun recovered => { recovered with live := .stamped }

theorem partial_restore_cannot_replace (state : State) :
    applyRestore { state with draft := .prefix } = none := by
  simp [applyRestore]

theorem changed_or_missing_has_committed_snapshot (cut : Cut)
    (changed : (interrupted cut).live = .changed ∨ (interrupted cut).live = .missing) :
    (interrupted cut).snapshot = .committed := by
  cases cut <;> simp_all [interrupted, applyRestore]

theorem recovery_retires_every_interrupted_snapshot (cut : Cut) :
    recover (interrupted cut) = some {} := by
  cases cut <;> rfl

theorem stamp_cannot_leave_snapshot_for_later_recovery (cut : Cut) :
    stampAfterRecovery (interrupted cut) = some { live := .stamped } := by
  simp [stampAfterRecovery, recovery_retires_every_interrupted_snapshot]

end LockRecovery

namespace Checkout

inductive Writer | first | second
  deriving DecidableEq, Repr

inductive Holder
  | idle
  | capturing (writer : Writer) (snapshot : Nat) (generated : Bool)
  deriving DecidableEq, Repr

structure Workspace where
  holder : Holder := .idle
  sidecar : Option Writer := none
  version : Nat := 0
  deriving DecidableEq, Repr

inductive Event | claim (writer : Writer) | generate (writer : Writer)
  | finish (writer : Writer) | stamp

def step (state : Workspace) : Event → Option Workspace
  | .claim writer => match state.holder with
    | .idle => some { state with holder := .capturing writer state.version false, sidecar := none }
    | _ => none
  | .generate writer => match state.holder with
    | .capturing active snapshot _ =>
      if active = writer then
        some { state with holder := .capturing active snapshot true, sidecar := some active }
      else none
    | .idle => none
  | .finish writer => match state.holder with
    | .capturing active _ true =>
      if active = writer then some { state with holder := .idle, sidecar := none } else none
    | _ => none
  | .stamp => match state.holder with
    | .idle => some { state with version := state.version + 1 }
    | _ => none

def safe (state : Workspace) : Prop := match state.holder with
  | .idle => state.sidecar = none
  | .capturing writer snapshot generated =>
    state.version = snapshot ∧ state.sidecar = (if generated then some writer else none)

theorem step_preserves_checkout (state next : Workspace) (event : Event)
    (valid : safe state) (taken : step state event = some next) : safe next := by
  cases event with
  | claim writer =>
    cases holder : state.holder <;> simp [step, holder] at taken
    cases taken
    simp [safe]
  | generate writer =>
    cases holder : state.holder with
    | idle => simp [step, holder] at taken
    | capturing owner snapshot generated =>
      simp [safe, holder] at valid
      simp [step, holder] at taken
      rcases taken with ⟨_, rfl⟩
      simp [safe, valid.1]
  | finish writer =>
    cases holder : state.holder with
    | idle => simp [step, holder] at taken
    | capturing owner snapshot generated =>
      cases generated <;> simp [step, holder] at taken
      rcases taken with ⟨_, rfl⟩
      rfl
  | stamp =>
    cases holder : state.holder <;> simp [step, holder] at taken
    cases taken
    simpa [safe, holder] using valid

def initial : Workspace := {}

def run (events : List Event) : Option Workspace :=
  events.foldlM step initial

theorem run_preserves_checkout (state final : Workspace) (events : List Event)
    (valid : safe state) (taken : events.foldlM step state = some final) : safe final := by
  induction events generalizing state with
  | nil => cases taken; exact valid
  | cons event rest ih =>
    cases advance : step state event with
    | none => simp [List.foldlM, advance] at taken
    | some next =>
      exact ih next (step_preserves_checkout _ _ _ valid advance)
        (by simpa [List.foldlM, advance] using taken)

theorem contenders_refused_while_live (state : Workspace) (owner contender : Writer)
    (snapshot : Nat) (generated : Bool)
    (held : state.holder = .capturing owner snapshot generated) :
    step state (.claim contender) = none ∧ step state .stamp = none := by
  simp [step, held]

def live : Workspace :=
  { holder := .capturing .first 0 true, sidecar := some .first }

theorem live_reachable : run [.claim .first, .generate .first] = some live := by decide

theorem unguarded_preclean_loses_live_sidecar : ¬ safe { live with sidecar := none } := by
  simp [safe, live]

theorem unguarded_stamp_invalidates_snapshot : ¬ safe { live with version := 1 } := by
  simp [safe, live]

end Checkout

namespace Isolation

inductive Bytes | original | stamped | late
  deriving DecidableEq, Repr

structure State where
  checkout : Bytes := .original
  oldWorkspace : Bytes := .original
  checkoutSidecar : Bool := false
  oldSidecar : Bool := false
  report : Option Bytes := none
  deriving DecidableEq, Repr

def finishCargo (state : State) (shared : Bool) : State :=
  if shared then { state with checkout := .late, checkoutSidecar := true }
  else { state with oldWorkspace := .late, oldSidecar := true }

def recordRetry (state : State) : State :=
  { state with report := some state.checkout }

def stamped : State := { checkout := .stamped }

def observed (finishAfterRetry : Bool) : State :=
  if finishAfterRetry then finishCargo (recordRetry stamped) false
  else recordRetry (finishCargo stamped false)

theorem surviving_cargo_preserves_checkout_and_report (state : State) :
    (finishCargo state false).checkout = state.checkout ∧
    (finishCargo state false).checkoutSidecar = state.checkoutSidecar ∧
    (finishCargo state false).report = state.report := by
  exact ⟨rfl, rfl, rfl⟩

theorem survivor_and_retry_commute (state : State) :
    recordRetry (finishCargo state false) = finishCargo (recordRetry state) false := by
  rfl

theorem retry_records_stamped_lock (after : Bool) :
    observed after = { checkout := .stamped, oldWorkspace := .late, oldSidecar := true, report := some .stamped } := by
  cases after <;> rfl

theorem shared_workspace_sometimes_corrupts_stamped_checkout :
    (finishCargo (recordRetry stamped) true).checkout ≠ .stamped := by decide

end Isolation

end ReleaseOracle.SbomCapture
