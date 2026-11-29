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

def resolveInterrupted (deadline grace observed : Nat) (ready : Option Nat) : Resolution :=
  resolve (min deadline observed) grace ready

theorem interrupt_prevents_handoff_at_its_observation (deadline grace observed ready : Nat)
    (stopped : observed ≤ ready) :
    (resolveInterrupted deadline grace observed (some ready)).transferred = false := by
  have late : ¬ ready < min deadline observed := by omega
  simp [resolveInterrupted, resolve, late]

theorem earlier_interrupt_uses_earlier_grace (deadline grace observed : Nat)
    (early : observed ≤ deadline) :
    (resolveInterrupted deadline grace observed none).returnedAt = observed + grace := by
  simp [resolveInterrupted, resolve, Nat.min_eq_right early]

theorem late_interrupt_keeps_original_cutoff (deadline grace observed : Nat)
    (late : deadline ≤ observed) :
    resolveInterrupted deadline grace observed = resolve deadline grace := by
  funext ready
  simp [resolveInterrupted, Nat.min_eq_left late]

example : resolveInterrupted 10 2 3 (some 6) = { returnedAt := 5, mayMarkAt := some 6 } := rfl

def preparationReadyAt (workspace monitor : Option Nat) : Option Nat := do
  let workspaceReady ← workspace
  let monitorReady ← monitor
  pure (max workspaceReady monitorReady)

theorem handoff_requires_workspace_and_monitor_before_deadline
    (deadline grace workspace monitor : Nat) :
    (resolve deadline grace (preparationReadyAt (some workspace) (some monitor))).transferred =
        true ↔ workspace < deadline ∧ monitor < deadline := by
  change (resolve deadline grace (some (max workspace monitor))).transferred =
    true ↔ workspace < deadline ∧ monitor < deadline
  rw [deadline_precedes_handoff]
  omega

theorem a_held_monitor_preserves_the_original_cutoff_and_does_not_authorize_cleanup
    (deadline grace workspace : Nat) :
    resolve deadline grace (preparationReadyAt (some workspace) none) =
      { returnedAt := deadline + grace } := rfl

theorem an_interrupt_during_monitor_startup_prevents_handoff
    (deadline grace observed workspace monitor : Nat) (stopped : observed ≤ monitor) :
    (resolveInterrupted deadline grace observed
      (preparationReadyAt (some workspace) (some monitor))).transferred = false := by
  change (resolveInterrupted deadline grace observed (some (max workspace monitor))).transferred =
    false
  apply interrupt_prevents_handoff_at_its_observation
  omega

end HoiminOracle.ReduceWorkspacePreparation
