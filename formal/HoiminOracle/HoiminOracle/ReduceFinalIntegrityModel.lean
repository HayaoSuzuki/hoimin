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

namespace ReadWait

inductive Waiter
  | waiting | dropped | accepted
  deriving DecidableEq

inductive Worker
  | queued | active | ready | stopped
  deriving DecidableEq

structure State where
  waiter : Waiter
  worker : Worker

def abandon (s : State) : State :=
  if s.waiter = .waiting then { s with waiter := .dropped } else s

def canBegin (s : State) : Bool :=
  decide (s.waiter = .waiting ∧ s.worker = .queued)

def canContinue (s : State) : Bool :=
  decide (s.waiter = .waiting ∧ s.worker = .active)

def checkpoint (s : State) : State :=
  if s.waiter = .dropped ∧ (s.worker = .queued ∨ s.worker = .active) then
    { s with worker := .stopped }
  else s

def complete (s : State) : State :=
  if s.worker = .active then { s with worker := .ready } else s

def accept (s : State) : State :=
  if s.waiter = .waiting ∧ s.worker = .ready then { s with waiter := .accepted } else s

theorem dropping_closes_worker_entry_and_checkpoints (s : State)
    (waiting : s.waiter = .waiting) :
    canBegin (abandon s) = false ∧ canContinue (abandon s) = false := by
  simp [abandon, canBegin, canContinue, waiting]

theorem dropped_active_worker_stops_at_the_next_checkpoint (s : State)
    (waiting : s.waiter = .waiting) (active : s.worker = .active) :
    (checkpoint (abandon s)).worker = .stopped := by
  simp [checkpoint, abandon, waiting, active]

theorem completion_after_drop_is_never_accepted (s : State)
    (waiting : s.waiter = .waiting) (active : s.worker = .active) :
    (complete (abandon s)).worker = .ready ∧
      accept (complete (abandon s)) = complete (abandon s) := by
  simp [abandon, complete, accept, waiting, active]

end ReadWait

end HoiminOracle.ReduceFinalIntegrity
