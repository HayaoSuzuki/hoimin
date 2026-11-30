namespace HoiminOracle.ReduceFinalReadWait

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

end HoiminOracle.ReduceFinalReadWait
