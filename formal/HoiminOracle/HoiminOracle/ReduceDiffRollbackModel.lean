import HoiminOracle.ReduceFinalArtifactsModel

namespace HoiminOracle.ReduceDiffRollback

inductive Entry
  | absent | sessionDiff | replacement | newOccupant
  deriving DecidableEq

structure Outcome where
  publicEntry : Entry
  captured : Entry
  removed : Entry
  rollbackFailed : Bool
  deriving DecidableEq

/-- The capture is the entry the rename actually moved. The earlier observation
does not authorize removal from the public name. -/
def settle (captured publicEntry : Entry) : Outcome :=
  if captured = .sessionDiff then ⟨publicEntry, .absent, .sessionDiff, false⟩
  else if publicEntry = .absent then ⟨captured, .absent, .absent, false⟩
  else ⟨publicEntry, captured, .absent, decide (captured ≠ .absent)⟩

theorem removal_requires_captured_session_identity (captured publicEntry : Entry) :
    (settle captured publicEntry).removed = .sessionDiff ↔ captured = .sessionDiff := by
  cases captured <;> cases publicEntry <;> decide

theorem replacement_survives_rollback (publicEntry : Entry) :
    (settle .replacement publicEntry).publicEntry = .replacement ∨
      (settle .replacement publicEntry).captured = .replacement := by
  cases publicEntry <;> decide

theorem restores_replacement_to_an_empty_name :
    settle .replacement .absent = ⟨.replacement, .absent, .absent, false⟩ := rfl

theorem restoration_collision_preserves_both_entries :
    settle .replacement .newOccupant = ⟨.newOccupant, .replacement, .absent, true⟩ := rfl

theorem rollback_does_not_override_primary_stop (primary reportFailure : Nat)
    (captured current : Entry) (prior : primary ≠ 0) :
    (ReduceFinalArtifacts.finish primary 0 reportFailure .published false
      (!(settle captured current).rollbackFailed)).code = primary := by
  exact ReduceFinalArtifacts.preserves_stop _ _ _ _ _ _ prior

example : (settle .replacement .absent).removed ≠ .replacement := by decide

end HoiminOracle.ReduceDiffRollback
