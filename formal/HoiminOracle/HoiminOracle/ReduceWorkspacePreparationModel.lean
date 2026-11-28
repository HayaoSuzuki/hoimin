namespace HoiminOracle.ReduceWorkspacePreparation

structure Resolution where
  transferred : Bool := false
  returnedAt : Nat
  mayMarkAt : Option Nat := none
  immediateCleanup : Bool := false
  deriving DecidableEq

/-- The ready time includes the owner's final preparation work. The waiter may
return while the owner is still active. Authorization is recorded only after
that owner has settled, even if no immediate cleanup time remains. -/
def resolve (deadline grace : Nat) (readyAt : Option Nat) : Resolution :=
  match readyAt with
  | none => { returnedAt := deadline + grace }
  | some ready =>
    if ready < deadline then { transferred := true, returnedAt := ready }
    else
      { returnedAt := min ready (deadline + grace)
        mayMarkAt := some ready
        immediateCleanup := decide (ready < deadline + grace) }

theorem held_owner_outlives_waiter_without_marking (deadline grace : Nat) :
    resolve deadline grace none = { returnedAt := deadline + grace } := rfl

theorem mark_requires_owner_completion (deadline grace tick : Nat) (ready : Option Nat)
    (marked : (resolve deadline grace ready).mayMarkAt = some tick) : ready = some tick := by
  cases ready with
  | none => simp [resolve] at marked
  | some ready =>
    by_cases timely : ready < deadline <;> simp_all [resolve]

theorem deadline_precedes_handoff (deadline grace ready : Nat) :
    (resolve deadline grace (some ready)).transferred = true ↔ ready < deadline := by
  by_cases timely : ready < deadline <;> simp [resolve, timely]

theorem cleanup_does_not_renew_grace (deadline grace ready : Nat)
    (cleanup : (resolve deadline grace (some ready)).immediateCleanup = true) :
    ready < deadline + grace := by
  by_cases timely : ready < deadline <;> simp [resolve, timely] at cleanup <;> assumption

example : resolve 10 2 (some 10) =
    { returnedAt := 10, mayMarkAt := some 10, immediateCleanup := true } := rfl

example : resolve 10 2 (some 13) = { returnedAt := 12, mayMarkAt := some 13 } := rfl

private def authorizeWhileHeld : Resolution := { returnedAt := 12, mayMarkAt := some 10 }

example : authorizeWhileHeld ≠ resolve 10 2 none := by decide

end HoiminOracle.ReduceWorkspacePreparation
