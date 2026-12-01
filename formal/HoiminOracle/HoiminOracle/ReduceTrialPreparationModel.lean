namespace HoiminOracle.ReduceTrialPreparation

inductive OwnerState where
  | active
  | terminatedByPanic
  | joined
  | joinedAfterPanic
  deriving DecidableEq

def OwnerState.joinObserved (owner : OwnerState) : Prop :=
  owner = .joined ∨ owner = .joinedAfterPanic

instance (owner : OwnerState) : Decidable owner.joinObserved :=
  inferInstanceAs (Decidable (owner = .joined ∨ owner = .joinedAfterPanic))

inductive TrialWait where
  | prepared (tick : Nat)
  | stopped (tick : Nat)
  deriving DecidableEq

def waitForPreparation (stop : Nat) (ready : Option Nat) : TrialWait :=
  match ready with
  | none => .stopped stop
  | some tick => if tick < stop then .prepared tick else .stopped stop

def canDispatch (stop : Option Nat) (owner : OwnerState) : Bool :=
  decide (stop = none ∧ owner = .joined)

def canAuthorizeCleanup (owner : OwnerState) (monitorJoined processQuiescent : Bool) : Bool :=
  decide (owner.joinObserved ∧ monitorJoined = true ∧ processQuiescent = true)

def canPublish (owner : OwnerState) (withinDiskLimits : Bool) : Bool :=
  decide (owner.joinObserved ∧ withinDiskLimits = true)

def waitForCleanup (cutoff : Nat) (join : Option Nat) : Option Nat :=
  join.filter (· ≤ cutoff)

theorem waiting_for_preparation_does_not_delay_the_stop (stop : Nat) :
    waitForPreparation stop none = .stopped stop := rfl

theorem completion_at_or_after_the_stop_cannot_win (stop ready : Nat)
    (late : stop ≤ ready) : waitForPreparation stop (some ready) = .stopped stop := by
  simp [waitForPreparation, Nat.not_lt.mpr late]

theorem stopping_before_completion_precludes_dispatch (stop : Nat) (owner : OwnerState) :
    canDispatch (some stop) owner = false := by
  simp [canDispatch]

theorem cleanup_authorization_requires_every_owner
    (owner : OwnerState) (monitorJoined processQuiescent : Bool)
    (authorized : canAuthorizeCleanup owner monitorJoined processQuiescent = true) :
    owner.joinObserved ∧ monitorJoined = true ∧ processQuiescent = true := by
  simpa [canAuthorizeCleanup] using authorized

theorem cleanup_wait_uses_the_established_cutoff (cutoff joined : Nat)
    (observed : waitForCleanup cutoff (some joined) ≠ none) : joined ≤ cutoff := by
  by_cases allowed : joined ≤ cutoff
  · exact allowed
  · simp [waitForCleanup, Option.filter, allowed] at observed

theorem a_capacity_sample_cannot_authorize_publication_while_preparing (reading : Bool) :
    canPublish .active reading = false := by
  simp [canPublish, OwnerState.joinObserved]

theorem unobserved_panic_cannot_authorize_finalization :
    canAuthorizeCleanup .terminatedByPanic true true = false ∧
      canPublish .terminatedByPanic true = false := by decide

theorem joined_panic_allows_finalization_with_the_other_gates_met :
    canAuthorizeCleanup .joinedAfterPanic true true = true ∧
      canPublish .joinedAfterPanic true = true := by decide

theorem joined_panic_cannot_authorize_dispatch (stop : Option Nat) :
    canDispatch stop .joinedAfterPanic = false := by
  simp [canDispatch]

structure Preparation where
  owner : OwnerState
  waiterAttached : Bool
  editAdmitted : Bool

def abandonWait (preparation : Preparation) : Preparation :=
  { preparation with waiterAttached := false }

def canAdmitWork (preparation : Preparation) (cutoff observedAt : Nat) : Bool :=
  preparation.waiterAttached && decide (observedAt < cutoff)

theorem abandoning_the_wait_closes_new_admission
    (preparation : Preparation) (cutoff observedAt : Nat) :
    canAdmitWork (abandonWait preparation) cutoff observedAt = false := rfl

theorem abandoning_the_wait_preserves_admitted_io_and_ownership (preparation : Preparation) :
    (abandonWait preparation).editAdmitted = preparation.editAdmitted ∧
      (abandonWait preparation).owner = preparation.owner := by
  exact ⟨rfl, rfl⟩

theorem abandoning_an_active_wait_does_not_authorize_cleanup
    (preparation : Preparation) (active : preparation.owner = .active) :
    canAuthorizeCleanup (abandonWait preparation).owner true true = false := by
  simp [abandonWait, canAuthorizeCleanup, OwnerState.joinObserved, active]

example : canAuthorizeCleanup .active true true = false := by decide

end HoiminOracle.ReduceTrialPreparation
