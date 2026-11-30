import HoiminOracle.ReduceDiffRollbackModel

namespace HoiminOracle.ReduceDiffRollbackDeadline

structure WaitResult where
  returnedAt : Nat
  confirmed : Bool := false
  recoveryName : Bool := false
  deriving DecidableEq

/-- The waiter can return before the worker finishes. A possible claim reserves
a recovery name before the namespace operation can start. -/
def wait (cutoff : Nat) (finishedAt : Option Nat) (claimAdmitted : Bool) : WaitResult :=
  match finishedAt with
  | some tick => if tick < cutoff then ⟨tick, true, false⟩ else ⟨cutoff, false, claimAdmitted⟩
  | none => ⟨cutoff, false, claimAdmitted⟩

def shorten (cutoff observedAt grace : Nat) : Nat := min cutoff (observedAt + grace)

def canClaim (cutoff tick : Nat) : Bool := decide (tick < cutoff)

theorem wait_never_extends_cutoff (cutoff : Nat) (finishedAt : Option Nat) (admitted : Bool) :
    (wait cutoff finishedAt admitted).returnedAt ≤ cutoff := by
  cases finishedAt with
  | none => simp [wait]
  | some tick =>
    by_cases timely : tick < cutoff
    · simp [wait, timely, Nat.le_of_lt timely]
    · simp [wait, timely]

theorem held_work_is_unconfirmed (cutoff : Nat) (admitted : Bool) :
    wait cutoff none admitted = ⟨cutoff, false, admitted⟩ := rfl

theorem equality_is_unconfirmed (cutoff : Nat) (admitted : Bool) :
    wait cutoff (some cutoff) admitted = ⟨cutoff, false, admitted⟩ := by simp [wait]

theorem shorter_cutoff_never_renews_grace (cutoff observedAt grace : Nat) :
    shorten cutoff observedAt grace ≤ cutoff ∧ shorten cutoff observedAt grace ≤ observedAt + grace :=
  ⟨Nat.min_le_left _ _, Nat.min_le_right _ _⟩

theorem no_new_claim_at_cutoff (cutoff tick : Nat) (expired : cutoff ≤ tick) :
    canClaim cutoff tick = false := by simp [canClaim, Nat.not_lt.mpr expired]

theorem dropping_the_waiter_closes_the_claim_window
    (cutoff droppedAt tick : Nat) (afterDrop : droppedAt ≤ tick) :
    canClaim (min cutoff droppedAt) tick = false :=
  no_new_claim_at_cutoff _ _ (Nat.le_trans (Nat.min_le_right cutoff droppedAt) afterDrop)

theorem admitted_replacement_remains_recoverable_after_waiter_returns (cutoff : Nat)
    (publicEntry : ReduceDiffRollback.Entry) :
    (wait cutoff none true).recoveryName = true ∧
      ((ReduceDiffRollback.settle .replacement publicEntry).publicEntry = .replacement ∨
       (ReduceDiffRollback.settle .replacement publicEntry).captured = .replacement) :=
  ⟨rfl, ReduceDiffRollback.replacement_survives_rollback publicEntry⟩

private def unboundedWait (eventualTick : Nat) : WaitResult := ⟨eventualTick, true, false⟩

example : unboundedWait 11 ≠ wait 10 (some 11) true := by decide

end HoiminOracle.ReduceDiffRollbackDeadline
