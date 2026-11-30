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

inductive RollbackThread where
  | blockingWorker
  | formerWaiter
  deriving DecidableEq

inductive AbandonedOwner where
  | queued
  | active
  | settledAt (tick : Nat)

structure AbandonedPreparation where
  waitEndedAt : Nat
  ownerPending : Bool := false
  rollbackAt : Option Nat := none
  rollbackThread : Option RollbackThread := none
  immediateCleanup : Bool := false
  deriving DecidableEq

def abandonmentCutoff (deadline grace abandoned : Nat) (priorStop : Option Nat) : Nat :=
  min (min deadline (priorStop.getD deadline)) abandoned + grace

def resolveAbandoned (deadline grace abandoned : Nat) (priorStop : Option Nat)
    (owner : AbandonedOwner) (rollbackAt : Option Nat) : AbandonedPreparation :=
  let pending : AbandonedPreparation := { waitEndedAt := abandoned, ownerPending := true }
  match owner, rollbackAt with
  | .queued, _ => { waitEndedAt := abandoned }
  | .settledAt ready, some rollback =>
    if max ready abandoned ≤ rollback then
      { waitEndedAt := abandoned
        rollbackAt := some rollback
        rollbackThread := some .blockingWorker
        immediateCleanup := decide (rollback < abandonmentCutoff deadline grace abandoned priorStop) }
    else pending
  | _, _ => pending

theorem abandoning_queued_preparation_has_no_rollback (deadline grace abandoned : Nat)
    (priorStop rollback : Option Nat) :
    resolveAbandoned deadline grace abandoned priorStop .queued rollback =
      { waitEndedAt := abandoned } := by
  cases rollback <;> rfl

theorem abandonment_preserves_an_active_owner (deadline grace abandoned : Nat)
    (priorStop rollback : Option Nat) :
    resolveAbandoned deadline grace abandoned priorStop .active rollback =
      { waitEndedAt := abandoned, ownerPending := true } := by
  cases rollback <;> rfl

theorem rollback_waits_for_abandonment_and_owner_settlement
    (deadline grace abandoned ready rollback : Nat) (priorStop : Option Nat) :
    (resolveAbandoned deadline grace abandoned priorStop (.settledAt ready) (some rollback)).rollbackAt =
      some rollback ↔ max ready abandoned ≤ rollback := by
  by_cases admitted : max ready abandoned ≤ rollback <;> simp [resolveAbandoned, admitted]

theorem abandoned_preparation_does_not_roll_back_on_waiter
    (deadline grace abandoned : Nat) (priorStop rollback : Option Nat)
    (owner : AbandonedOwner) :
    (resolveAbandoned deadline grace abandoned priorStop owner rollback).rollbackThread ≠
      some .formerWaiter := by
  cases owner <;> cases rollback <;> simp [resolveAbandoned]
  split <;> simp

theorem abandonment_keeps_an_earlier_cutoff (deadline grace abandoned observed : Nat)
    (earlier : min deadline observed ≤ abandoned) :
    abandonmentCutoff deadline grace abandoned (some observed) = min deadline observed + grace := by
  simp [abandonmentCutoff, Nat.min_eq_left earlier]

theorem abandoned_cleanup_requires_remaining_time (deadline grace abandoned ready rollback : Nat)
    (priorStop : Option Nat) :
    (resolveAbandoned deadline grace abandoned priorStop (.settledAt ready) (some rollback)).immediateCleanup =
      true ↔ max ready abandoned ≤ rollback ∧
        rollback < abandonmentCutoff deadline grace abandoned priorStop := by
  by_cases admitted : max ready abandoned ≤ rollback <;> simp [resolveAbandoned, admitted]

example : resolveAbandoned 10 2 3 none (.settledAt 2) (some 3) =
    { waitEndedAt := 3, rollbackAt := some 3,
      rollbackThread := some .blockingWorker, immediateCleanup := true } := rfl

example : resolveAbandoned 10 2 3 none (.settledAt 2) (some 5) =
    { waitEndedAt := 3, rollbackAt := some 5, rollbackThread := some .blockingWorker } := rfl

example : resolveAbandoned 10 2 6 (some 3) (.settledAt 4) (some 6) =
    { waitEndedAt := 6, rollbackAt := some 6, rollbackThread := some .blockingWorker } := rfl

/-- The first tick at which a worker may retire a ready receipt on its own.
A timely claim has already taken the owner out of the receipt. -/
def receiptRetirementAt (deadline ready : Nat) (claimAt : Option Nat) : Option Nat :=
  match claimAt with
  | some tick =>
    if ready ≤ tick ∧ tick < deadline then none else some (max deadline ready)
  | none => some (max deadline ready)

theorem a_parked_waiter_does_not_postpone_worker_admission (deadline ready : Nat)
    (settled : ready ≤ deadline) :
    receiptRetirementAt deadline ready none = some deadline := by
  simp [receiptRetirementAt, Nat.max_eq_left settled]

theorem a_timely_claim_excludes_worker_admission (deadline ready tick : Nat)
    (settled : ready ≤ tick) (timely : tick < deadline) :
    receiptRetirementAt deadline ready (some tick) = none := by
  simp [receiptRetirementAt, settled, timely]

theorem claiming_at_the_deadline_does_not_prevent_retirement (deadline ready : Nat)
    (settled : ready ≤ deadline) :
    receiptRetirementAt deadline ready (some deadline) = some deadline := by
  simp [receiptRetirementAt, Nat.max_eq_left settled]

end HoiminOracle.ReduceWorkspacePreparation
