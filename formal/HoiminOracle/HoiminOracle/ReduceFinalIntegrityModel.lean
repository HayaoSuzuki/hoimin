namespace HoiminOracle.ReduceFinalIntegrity

inductive Integrity where
  | verified
  | changed
  | unconfirmed
  deriving DecidableEq

def accept (cutoff : Nat) (completion : Option (Nat × Bool)) : Integrity :=
  match completion with
  | none => .unconfirmed
  | some (tick, intact) =>
      if tick < cutoff then
        if intact then .verified else .changed
      else .unconfirmed

def canPublishDiff (certified : Bool) (integrity : Integrity) : Bool :=
  certified && decide (integrity = .verified)

def stopCode (prior : Option Nat) (unconfirmedStop : Nat) : Integrity → Option Nat
  | .verified => prior
  | .changed => some 3
  | .unconfirmed => prior.or (some unconfirmedStop)

theorem late_completion_cannot_supply_integrity (cutoff tick : Nat) (intact : Bool)
    (late : cutoff ≤ tick) : accept cutoff (some (tick, intact)) = .unconfirmed := by
  simp [accept, Nat.not_lt.mpr late]

theorem diff_requires_a_timely_success (cutoff : Nat) (certified : Bool)
    (completion : Option (Nat × Bool)) (published : canPublishDiff certified (accept cutoff completion) = true) :
    certified = true ∧ ∃ tick, completion = some (tick, true) ∧ tick < cutoff := by
  cases completion with
  | none => simp [accept, canPublishDiff] at published
  | some completion =>
      rcases completion with ⟨tick, intact⟩
      by_cases timely : tick < cutoff
      · cases intact <;> simp_all [accept, canPublishDiff]
      · simp [accept, canPublishDiff, timely] at published

theorem unconfirmed_integrity_keeps_the_prior_stop (prior later : Nat) :
    stopCode (some prior) later .unconfirmed = some prior := rfl

theorem confirmed_change_controls_the_exit (prior : Option Nat) (later : Nat) :
    stopCode prior later .changed = some 3 := rfl

end HoiminOracle.ReduceFinalIntegrity
