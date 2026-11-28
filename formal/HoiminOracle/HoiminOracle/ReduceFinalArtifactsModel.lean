namespace HoiminOracle.ReduceFinalArtifacts

inductive Artifact
  | absent | existing | published
  deriving DecidableEq

structure Outcome where
  code : Nat
  diff : Artifact
  report : Artifact
  rollbackFailed : Bool
  deriving DecidableEq

/-- Zero is successful completion. A later delivery error supplies the status when
no earlier stage has failed. -/
def firstFailure (earlier later : Nat) : Nat :=
  if earlier = 0 then later else earlier

def finish (stop diffError reportError : Nat) (diff : Artifact) (hadReport unlinked : Bool) : Outcome :=
  let failure := if hadReport then 3 else reportError
  let rollback := decide (failure ≠ 0 ∧ diff = .published)
  { code := firstFailure (firstFailure stop diffError) failure
    diff := if rollback && unlinked then .absent else diff
    report := if hadReport then .existing else if failure = 0 then .published else .absent
    rollbackFailed := rollback && !unlinked }

theorem preserves_stop (stop diffError reportError : Nat) (diff : Artifact)
    (hadReport unlinked : Bool) (stopped : stop ≠ 0) :
    (finish stop diffError reportError diff hadReport unlinked).code = stop := by
  simp [finish, firstFailure, stopped]

theorem earliest_publication_failure (diffError reportError : Nat) (diff : Artifact)
    (hadReport unlinked : Bool) (failed : diffError ≠ 0) :
    (finish 0 diffError reportError diff hadReport unlinked).code = diffError := by
  simp [finish, firstFailure, failed]

theorem preserves_existing_diff (stop diffError reportError : Nat) (hadReport unlinked : Bool) :
    (finish stop diffError reportError .existing hadReport unlinked).diff = .existing := by
  simp [finish]

theorem preserves_existing_report (stop diffError reportError : Nat) (diff : Artifact)
    (unlinked : Bool) :
    (finish stop diffError reportError diff true unlinked).report = .existing := rfl

theorem unreported_diff_requires_failed_rollback (stop diffError reportError : Nat)
    (diff : Artifact) (hadReport unlinked : Bool) :
    let result := finish stop diffError reportError diff hadReport unlinked
    result.report ≠ .published → result.diff = .published → result.rollbackFailed = true := by
  cases diff <;> cases hadReport <;> cases unlinked <;>
    by_cases failed : reportError = 0 <;> simp_all [finish]

example : (finish 2 0 0 .absent true true).code ≠ 3 := by decide
example : (finish 130 3 0 .existing false true).code ≠ 3 := by decide
example : (finish 4 0 0 .published true true).diff ≠ .published := by decide

end HoiminOracle.ReduceFinalArtifacts
