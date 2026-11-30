namespace HoiminOracle.ReduceTrialPublication

inductive Receipt
  | pending | published (stagingClean : Bool) | rejected (stagingClean : Bool)
  deriving DecidableEq

inductive Stop
  | deadline | interrupted | disk | abandoned
  deriving DecidableEq

structure Evidence where
  joined : Bool
  recorded : Bool
  canFinalize : Bool
  stop : Option Stop
  deriving DecidableEq

def mayStart (cutoff tick : Nat) (stopped disk : Bool) : Bool :=
  decide (tick < cutoff) && !stopped && !disk

def mayInstallAfterPreparation (cutoff started ready : Nat) (stopped disk : Bool) : Bool :=
  mayStart cutoff started false false && mayStart cutoff ready stopped disk

def acknowledge (prior : Option Stop) (receipt : Receipt) : Evidence :=
  match receipt with
  | .pending => ⟨false, false, false, prior⟩
  | .published stagingClean => ⟨true, true, stagingClean, prior⟩
  | .rejected stagingClean => ⟨true, false, stagingClean, prior⟩

theorem expired_publication_cannot_begin (cutoff tick : Nat) (stopped disk : Bool)
    (expired : cutoff ≤ tick) : mayStart cutoff tick stopped disk = false := by
  simp [mayStart, Nat.not_lt.mpr expired]

theorem a_cancellation_closes_admission (cutoff tick : Nat) (disk : Bool) :
    mayStart cutoff tick true disk = false := by simp [mayStart]

theorem preparation_cannot_carry_permission_past_a_stop (cutoff started ready : Nat)
    (stopped disk : Bool) (closed : cutoff ≤ ready ∨ stopped = true ∨ disk = true) :
    mayInstallAfterPreparation cutoff started ready stopped disk = false := by
  rcases closed with late | cancelled | diskStopped
  · simp [mayInstallAfterPreparation, mayStart, Nat.not_lt.mpr late]
  · simp [mayInstallAfterPreparation, mayStart, cancelled]
  · simp [mayInstallAfterPreparation, mayStart, diskStopped]

theorem a_pending_receipt_never_authorizes_finalization (prior : Option Stop) :
    (acknowledge prior .pending).canFinalize = false := rfl

theorem an_abandoned_wait_closes_admission_and_preserves_a_published_receipt
    (cutoff started ready : Nat) (disk stagingClean : Bool) :
    mayInstallAfterPreparation cutoff started ready true disk = false ∧
      (acknowledge (some .abandoned) (.published stagingClean)).recorded = true ∧
      (acknowledge (some .abandoned) (.published stagingClean)).canFinalize = stagingClean :=
  ⟨preparation_cannot_carry_permission_past_a_stop _ _ _ _ _ (Or.inr (Or.inl rfl)), rfl, rfl⟩

theorem a_late_publication_is_recorded_without_replacing_the_stop
    (prior : Stop) (stagingClean : Bool) :
    (acknowledge (some prior) (.published stagingClean)).recorded = true ∧
      (acknowledge (some prior) (.published stagingClean)).stop = some prior :=
  ⟨rfl, rfl⟩

theorem a_conflict_cannot_create_observation (prior : Option Stop) (stagingClean : Bool) :
    (acknowledge prior (.rejected stagingClean)).recorded = false := rfl

theorem finalization_requires_join (prior : Option Stop) (receipt : Receipt)
    (allowed : (acknowledge prior receipt).canFinalize = true) :
    (acknowledge prior receipt).joined = true := by
  cases receipt <;> simp_all [acknowledge]

example : (acknowledge (some .deadline) (.published false)).canFinalize = false := rfl
example : Evidence.mk true false true (some .interrupted) ≠
    acknowledge (some .interrupted) (.published true) := by decide

end HoiminOracle.ReduceTrialPublication
