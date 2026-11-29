namespace HoiminOracle.ReduceVariantPreparation

inductive Worker
  | rendering | hashing | ready | invalid
  deriving DecidableEq

inductive Decision
  | waiting | accepted | rejected | deadline | interrupted | diskStopped
  deriving DecidableEq

/-- The tick belongs to the waiting session. The worker can only produce data. -/
def observe (deadline tick : Nat) (signal disk : Bool) (worker : Worker) : Decision :=
  if deadline ≤ tick then .deadline
  else if signal then .interrupted
  else if disk then .diskStopped
  else match worker with
    | .ready => .accepted
    | .invalid => .rejected
    | .rendering | .hashing => .waiting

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
