namespace HoiminOracle.ReduceVariantPreparation

inductive Worker
  | queued | rendering | rendered | hashing | hashed | ready | invalid | stopped
  deriving DecidableEq

inductive Decision
  | waiting | accepted | rejected | deadline | interrupted | diskStopped | abandoned
  deriving DecidableEq

/-- The tick belongs to the waiting session. The worker can only produce data. -/
def observe (deadline tick : Nat) (signal disk : Bool) (worker : Worker) : Decision :=
  if deadline ≤ tick then .deadline
  else if signal then .interrupted
  else if disk then .diskStopped
  else match worker with
    | .ready => .accepted
    | .invalid => .rejected
    | .queued | .rendering | .rendered | .hashing | .hashed | .stopped => .waiting

def receive (current : Decision) (deadline tick : Nat) (signal disk : Bool)
    (worker : Worker) : Decision :=
  match current with
  | .waiting => observe deadline tick signal disk worker
  | terminal => terminal

theorem expired_worker_never_hides_deadline (deadline tick : Nat) (signal disk : Bool)
    (worker : Worker) (expired : deadline ≤ tick) :
    observe deadline tick signal disk worker = .deadline := by
  simp [observe, expired]

theorem interrupt_precedes_disk_stop (deadline tick : Nat) (disk : Bool)
    (worker : Worker) (early : tick < deadline) :
    observe deadline tick true disk worker = .interrupted := by
  simp [observe, Nat.not_le.mpr early]

theorem disk_stop_does_not_wait_for_worker (deadline tick : Nat)
    (worker : Worker) (early : tick < deadline) :
    observe deadline tick false true worker = .diskStopped := by
  simp [observe, Nat.not_le.mpr early]

theorem accepted_requires_rendered_and_hashed_bytes (deadline tick : Nat)
    (signal disk : Bool) (worker : Worker) :
    observe deadline tick signal disk worker = .accepted ↔
      tick < deadline ∧ signal = false ∧ disk = false ∧ worker = .ready := by
  by_cases expired : deadline ≤ tick
  · simp [observe, expired, Nat.not_lt.mpr expired]
  · have early := Nat.lt_of_not_ge expired
    cases signal <;> cases disk <;> cases worker <;> simp [observe, expired, early]

theorem later_completion_cannot_change_stop (stop : Decision) (deadline tick : Nat)
    (signal disk : Bool) (worker : Worker)
    (stopped : stop = .deadline ∨ stop = .interrupted ∨ stop = .diskStopped) :
    receive stop deadline tick signal disk worker = stop := by
  rcases stopped with rfl | rfl | rfl <;> rfl

def admitsWork (current : Decision) (deadline tick : Nat) : Bool :=
  decide (current = .waiting ∧ tick < deadline)

theorem abandonment_prevents_new_work (deadline tick : Nat) :
    admitsWork .abandoned deadline tick = false := by
  simp [admitsWork]

theorem worker_cutoff_does_not_require_the_waiter_to_observe_it (deadline tick : Nat)
    (expired : deadline ≤ tick) :
    admitsWork .waiting deadline tick = false := by
  simp [admitsWork, Nat.not_lt.mpr expired]

theorem a_late_result_cannot_change_abandonment (deadline tick : Nat) (signal disk : Bool)
    (worker : Worker) :
    receive .abandoned deadline tick signal disk worker = .abandoned := rfl

private def waitForWorker (deadline tick : Nat) (signal disk : Bool) (worker : Worker) : Decision :=
  if worker = .rendering ∨ worker = .hashing then .waiting
  else observe deadline tick signal disk worker

private def acceptUnhashed (deadline tick : Nat) (signal disk : Bool) (worker : Worker) : Decision :=
  observe deadline tick signal disk (if worker = .hashing then .ready else worker)

example : waitForWorker 10 10 false false .rendering ≠ observe 10 10 false false .rendering :=
  by decide

example : acceptUnhashed 10 3 false false .hashing ≠ observe 10 3 false false .hashing :=
  by decide

end HoiminOracle.ReduceVariantPreparation
