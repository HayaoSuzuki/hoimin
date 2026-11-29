import HoiminOracle.SnapshotReadModel

namespace HoiminOracle.ReduceArtifactCopy

inductive Outcome
  | lengthMismatch | grew | shrank | published (bytes : Nat)
  deriving DecidableEq

/-- The retained count was admitted before metadata was checked. The file may
change length before the bounded transfer reads it. Failed writes roll back. -/
def copy (retained observed available : Nat) : Outcome :=
  if observed != retained then .lengthMismatch
  else if available > retained then .grew
  else if available < retained then .shrank
  else .published available

theorem publication_matches_admission (retained observed available bytes : Nat)
    (success : copy retained observed available = .published bytes) : bytes = retained := by
  unfold copy at success
  split at success
  · contradiction
  · split at success
    · contradiction
    · split at success
      · contradiction
      · injection success with written
        omega

theorem mismatch_rejects_before_transfer (retained observed available : Nat)
    (mismatch : observed ≠ retained) : copy retained observed available = .lengthMismatch := by
  simp [copy, mismatch]

def transfer (retained : Nat) (calls : List SnapshotRead.Call) : Nat :=
  SnapshotRead.drainDelivered retained calls

theorem partial_writes_stay_within_admission (retained : Nat) (calls : List SnapshotRead.Call) :
    transfer retained calls ≤ retained :=
  SnapshotRead.drain_delivers_at_most_budget retained calls

private def remeasure (retained observed available : Nat) : Outcome :=
  if observed != retained then .lengthMismatch else .published available

example : copy 2 2 2 = .published 2 := rfl
example : copy 0 0 0 = .published 0 := rfl
example : copy 2 3 2 = .lengthMismatch := rfl
example : copy 2 2 3 = .grew := rfl
example : copy 2 2 1 = .shrank := rfl
example : remeasure 2 2 3 ≠ copy 2 2 3 := by decide
example : remeasure 2 2 1 ≠ copy 2 2 1 := by decide

end HoiminOracle.ReduceArtifactCopy
