/- Capture begins after a successful read of a regular Cargo.lock. Commands
   and filesystem faults supply their resulting disk observations. The model
   does not assume that raising an exception rolls back a write. -/
namespace HoiminOracle.SbomCapture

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
  | precleanFailed | inspectFailed | restoreFailed | cleanupFailed
  | bodyFailed (failure : Body) | changedLock | mkdirFailed | writeFailed | success
  deriving DecidableEq, Repr

/-- Classification by the file receiving the write, including path aliases. -/
inductive Destination | separate | lock | sidecar (index : Nat)
  deriving DecidableEq, Repr

inductive Write | mkdirFailed | failed | truncated | prefixWritten | writtenWithoutSuccess | written
  deriving DecidableEq, Repr

inductive Output | previous | prefix | capture
  deriving DecidableEq, Repr

structure Attempt where
  stale : List Sidecar
  body : Body := .complete
  lock : Lock := .original
  generated : List Sidecar
  inspectOK : Bool := true
  restoreFailedWith : Option Lock := none
  destination : Destination := .separate
  write : Write := .written

structure Observation where
  result : Outcome
  lock : Lock
  sidecars : List Sidecar
  /-- What was written to the output pathname. Before a write, an alias can
      still change through the earlier lock and sidecar operations. -/
  output : Output
  deriving DecidableEq, Repr

def finish (files : List Sidecar) (destination : Destination) (write : Write) : Observation :=
  let (result, output) := match write with
    | .mkdirFailed => (Outcome.mkdirFailed, Output.previous)
    | .failed => (.writeFailed, .previous)
    | .truncated | .prefixWritten => (.writeFailed, .prefix)
    | .writtenWithoutSuccess => (.writeFailed, .capture)
    | .written => (.success, .capture)
  match destination with
  | .separate => ⟨result, .original, files, output⟩
  | .lock =>
    let lock := match output with | .previous => Lock.original | .prefix => .prefix | .capture => .capture
    ⟨result, lock, files, output⟩
  | .sidecar index =>
    let files := match output with
      | .previous => files
      | .prefix => files.set index .prefix
      | .capture => files.set index .capture
    ⟨result, .original, files, output⟩

def afterBody (attempt : Attempt) : Observation :=
  if !attempt.inspectOK then ⟨.inspectFailed, attempt.lock, attempt.generated, .previous⟩
  else if attempt.lock != .original && attempt.restoreFailedWith.isSome then
    ⟨.restoreFailed, attempt.restoreFailedWith.getD attempt.lock, attempt.generated, .previous⟩
  else
    let cleaned := clean attempt.generated
    if !cleaned.ok then ⟨.cleanupFailed, .original, cleaned.files, .previous⟩
    else if attempt.body != .complete then ⟨.bodyFailed attempt.body, .original, cleaned.files, .previous⟩
    else if attempt.lock != .original then ⟨.changedLock, .original, cleaned.files, .previous⟩
    else finish cleaned.files attempt.destination attempt.write

def capture (attempt : Attempt) : Observation :=
  let cleaned := clean attempt.stale
  if !cleaned.ok then ⟨.precleanFailed, .original, cleaned.files, .previous⟩
  else afterBody attempt

theorem cargo_failure_survives_successful_cleanup (attempt : Attempt)
    (started : (clean attempt.stale).ok = true)
    (inspected : attempt.inspectOK = true)
    (restored : attempt.restoreFailedWith = none)
    (cleaned : (clean attempt.generated).ok = true)
    (failed : attempt.body ≠ .complete) :
    capture attempt = ⟨.bodyFailed attempt.body, .original,
      List.replicate attempt.generated.length .missing, .previous⟩ := by
  simp [capture, afterBody, started, inspected, restored, cleaned, failed, clean_success _ cleaned]

theorem success_separate_keeps_lock_and_clears_sidecars (attempt : Attempt)
    (separate : attempt.destination = .separate) (success : (capture attempt).result = .success) :
    capture attempt = ⟨.success, .original, List.replicate attempt.generated.length .missing, .capture⟩ := by
  have cleanGenerated : (clean attempt.generated).ok = true := by
    unfold capture afterBody at success
    by_cases cleaned : (clean attempt.generated).ok
    · exact cleaned
    · simp [cleaned] at success
      repeat (first | contradiction | split at success)
  unfold capture afterBody at success ⊢
  simp only [cleanGenerated, Bool.not_true, Bool.false_eq_true, if_false] at success ⊢
  repeat (first | contradiction | split at success)
  all_goals
    cases written : attempt.write <;>
      simp_all [finish, clean_success _ cleanGenerated]

/-- The CLI accepts a caller-supplied output path after cleanup. These are
    witnesses for two direct aliases; release workflows use separate paths. -/
def aliasAttempt (destination : Destination) : Attempt :=
  { stale := List.replicate 4 .file, generated := List.replicate 4 .file, destination := destination }

theorem output_can_overwrite_lock :
    capture (aliasAttempt .lock) = ⟨.success, .capture, List.replicate 4 .missing, .capture⟩ := by decide

theorem output_can_recreate_sidecar :
    capture (aliasAttempt (.sidecar 0)) =
      ⟨.success, .original, [.capture, .missing, .missing, .missing], .capture⟩ := by decide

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

end HoiminOracle.SbomCapture
