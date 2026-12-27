import ReleaseOracle.ReleaseRecoveryTrace

namespace ReleaseOracle.ReleaseArtifactHandoff.RecoveryTrace
open AssemblyRecovery

-- An attempt by a new caller observes a busy parent whenever a writer
-- already holds it. No caller can re-enter through an existing lease.
def snapshot (s : Frame) : AssemblyRecovery.State :=
  ⟨s.stage, s.output, s.phase.owner.isSome, s.busy⟩

def removalSteps : Stage → Nat
  | .ready | .checksumDraft => 4
  | .partialCopy => 3
  | .marked => 2
  | .empty => 1
  | .absent | .foreign => 0

-- Run a single attempt without further faults, competition or lock changes.
-- The caller has to check the stage even when the destination exists.
def afterAcquire (stage : Stage) (output : Output) (busy : Bool) : List Event :=
  if busy || stage == .foreign then [.refuse]
  else List.replicate (removalSteps stage) .reclaim ++
    if output == .absent then
      [.reserve, .prepare, .prepare, .prepare, .prepare, .install, .reclaim, .reclaim, .finish]
    else [.reject]

def retryEvents (s : Frame) (w : Writer) : List Event :=
  if s.phase.owner.isSome then [] else .acquire w :: afterAcquire s.stage s.output s.busy

-- Reject accidental stuttering, including attempts to use a disabled action.
def execute : Frame → List Event → Option Frame
  | s, [] => some s
  | s, event :: rest =>
    let next := step s event
    if next == s then none else execute next rest

theorem execute_agrees_with_step (s final : Frame) (events : List Event)
    (ran : execute s events = some final) : events.foldl step s = final := by
  induction events generalizing s with
  | nil => simpa [execute] using ran
  | cons e rest ih =>
    simp only [execute] at ran
    split at ran
    · contradiction
    · exact ih _ ran

def terminal : Phase → Option Decision
  | .draftLocked => some .busy
  | .foreignStage => some .foreignStage
  | .destinationExists => some .destinationExists
  | .published => some .assembled
  | _ => none

private def observe (parentBusy : Bool) (final : Frame) : Option (Decision × AssemblyRecovery.State) :=
  (if parentBusy then some Decision.busy else terminal final.phase).map
    (fun result => (result, snapshot final))

def retryOutcome (s : Frame) (w : Writer) : Option (Decision × AssemblyRecovery.State) :=
  (execute s (retryEvents s w)).bind (observe s.phase.owner.isSome)

theorem retry_bound (s : Frame) (w : Writer) : (retryEvents s w).length ≤ 14 := by
  have cost : removalSteps s.stage ≤ 4 := by cases s.stage <;> decide
  simp only [retryEvents, afterAcquire]
  split
  · simp
  split
  · simp
  split <;> simp <;> omega

private theorem after_acquire_matches (w : Writer) (stage : Stage) (output : Output)
    (busy : Bool) (valid : busy = true → stage ≠ .foreign) :
    (execute ⟨.reclaiming w, stage, output, busy⟩ (afterAcquire stage output busy)).bind
      (observe false) = some (retry ⟨stage, output, false, busy⟩) := by
  cases busy
  · cases stage <;> cases output <;> cases w <;> rfl
  · simp at valid
    cases stage <;> first | contradiction | rfl

theorem retry_matches (s : Frame) (w : Writer) (safe : Safe s) :
    retryOutcome s w = some (retry (snapshot s)) := by
  cases owner : s.phase.owner with
  | some other =>
    simp [retryOutcome, retryEvents, owner, execute, observe, retry, snapshot]
  | none =>
    have changed : { s with phase := .reclaiming w } ≠ s := by
      intro eq
      have h := congrArg (fun t : Frame => t.phase.owner) eq
      change some w = s.phase.owner at h
      rw [owner] at h
      contradiction
    have valid : s.busy = true → s.stage ≠ .foreign := by
      intro busy foreign
      have held := safe.1 busy
      simp [foreign] at held
    simp only [retryOutcome, retryEvents, owner, Option.isSome_none, Bool.false_eq_true,
      ite_false, execute, step, Option.isNone_none, ite_true, beq_iff_eq, changed, snapshot]
    exact after_acquire_matches w s.stage s.output s.busy valid

theorem retry_after_history (history : List Event) (w : Writer) :
    let s := history.foldl step ({} : Frame)
    let plan := retryEvents s w
    plan.length ≤ 14 ∧ execute s plan = some (plan.foldl step s) ∧
      retryOutcome s w = some (retry (snapshot s)) := by
  intro s plan
  have result : retryOutcome s w = some (retry (snapshot s)) :=
    retry_matches _ w (history_safe history)
  refine ⟨retry_bound s w, ?_, result⟩
  cases ran : execute s plan with
  | none =>
    change (execute s plan).bind _ = _ at result
    simp [ran] at result
  | some final => rw [execute_agrees_with_step s final plan ran]

theorem interrupted_checksum_attains_bound :
    let history : List Event := [.acquire .a, .reserve, .prepare, .prepare, .prepare, .interrupt]
    let s := history.foldl step ({} : Frame)
    (retryEvents s .b).length = 14 ∧
      retryOutcome s .b = some (.assembled, ⟨.absent, .installed, false, false⟩) := by
  decide

end ReleaseOracle.ReleaseArtifactHandoff.RecoveryTrace
