namespace HoiminOracle.ExecutionDiskSample

inductive Reading | held | healthy | denied
  deriving DecidableEq

inductive Signal | none | received | failed
  deriving DecidableEq

inductive Outcome | waiting | admitted | diskStop | cancelled | deadline | interrupt | signalFailure
  deriving DecidableEq

structure Observation where
  reading : Reading
  cancelled : Bool
  expired : Bool
  signal : Signal

def observe (sample : Observation) : Outcome :=
  if sample.cancelled then .cancelled
  else if sample.expired then .deadline
  else match sample.signal with
    | .received => .interrupt
    | .failed => .signalFailure
    | .none => match sample.reading with
      | .held => .waiting
      | .healthy => .admitted
      | .denied => .diskStop

theorem cancellation_does_not_wait_for_reading (sample : Observation) (cancelled : sample.cancelled = true) :
    observe sample = .cancelled := by
  simp [observe, cancelled]

theorem deadline_preempts_sample (sample : Observation)
    (live : sample.cancelled = false) (expired : sample.expired = true) :
    observe sample = .deadline := by
  simp [observe, live, expired]

theorem admission_requires_healthy_reading_without_stop (sample : Observation) :
    observe sample = .admitted ↔ sample.reading = .healthy ∧ sample.cancelled = false ∧
      sample.expired = false ∧ sample.signal = .none := by
  rcases sample with ⟨reading, cancelled, expired, signal⟩
  cases reading <;> cases cancelled <;> cases expired <;> cases signal <;> decide

def retireProcess (afterProcess : Bool) (outcome : Outcome) : Bool :=
  afterProcess && decide (outcome ≠ .waiting)

theorem cancelling_after_process_retires_completion (sample : Observation)
    (cancelled : sample.cancelled = true) : retireProcess true (observe sample) = true := by
  rw [cancellation_does_not_wait_for_reading sample cancelled]
  decide

end HoiminOracle.ExecutionDiskSample
