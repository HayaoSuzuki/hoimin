namespace HoiminOracle.ReduceFinalArtifactRender

inductive Diff
  | absent | existing | publishedBySession
  deriving DecidableEq

def primary (earlier diff report : Option Nat) : Option Nat :=
  earlier.or (diff.or report)

def acceptBytes (cutoff observedAt : Nat) (interrupted ready : Bool) : Bool :=
  decide (observedAt < cutoff) && !interrupted && ready

def afterReport (diff : Diff) (reportPublished rollbackCompleted : Bool) : Diff :=
  if !reportPublished && rollbackCompleted && decide (diff = .publishedBySession) then .absent
  else diff

theorem preserves_first_stop (earlier : Nat) (diff report : Option Nat) :
    primary (some earlier) diff report = some earlier := rfl

theorem report_stop_preserves_diff_failure (diff : Nat) (report : Option Nat) :
    primary none (some diff) report = some diff := rfl

theorem acceptance_requires_time_and_completed_render
    (cutoff observedAt : Nat) (interrupted ready : Bool) :
    acceptBytes cutoff observedAt interrupted ready = true ↔
      observedAt < cutoff ∧ interrupted = false ∧ ready = true := by
  simp [acceptBytes, Bool.and_eq_true, and_assoc]

theorem expired_render_is_never_accepted (cutoff observedAt : Nat) (interrupted ready : Bool)
    (expired : cutoff ≤ observedAt) : acceptBytes cutoff observedAt interrupted ready = false := by
  simp [acceptBytes, Nat.not_lt.mpr expired]

theorem stopped_render_is_never_accepted (cutoff observedAt : Nat) (ready : Bool) :
    acceptBytes cutoff observedAt true ready = false := by
  simp [acceptBytes]

theorem report_failure_removes_only_session_diff (diff : Diff) :
    afterReport diff false true = .absent ↔ diff = .absent ∨ diff = .publishedBySession := by
  cases diff <;> decide

theorem preexisting_diff_survives (reportPublished rollbackCompleted : Bool) :
    afterReport .existing reportPublished rollbackCompleted = .existing := by
  cases reportPublished <;> cases rollbackCompleted <;> rfl

theorem skipped_rollback_keeps_session_diff :
    afterReport .publishedBySession false false = .publishedBySession := rfl

private def waitForCompletion (ready : Bool) : Bool := ready

example : waitForCompletion true ≠ acceptBytes 10 10 false true := by decide
example : waitForCompletion true ≠ acceptBytes 10 3 true true := by decide

end HoiminOracle.ReduceFinalArtifactRender
