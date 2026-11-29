namespace HoiminOracle.ReduceInputStop

inductive InputResult
  | pending | valid | invalid
  deriving DecidableEq

inductive Decision
  | waiting | accepted | invalidInput | deadline | interrupted
  deriving DecidableEq

/-- The time is the session's observation time. An in-flight read owns no
authority to create output, including after the session stops waiting. -/
def observe (deadline tick : Nat) (signal : Bool) (result : InputResult) : Decision :=
  if deadline ≤ tick then .deadline
  else if signal then .interrupted
  else match result with
    | .pending => .waiting
    | .valid => .accepted
    | .invalid => .invalidInput

theorem deadline_wins_at_equality (deadline tick : Nat) (signal : Bool) (result : InputResult)
    (expired : deadline ≤ tick) : observe deadline tick signal result = .deadline := by
  simp [observe, expired]

theorem interrupt_wins_before_deadline (deadline tick : Nat) (result : InputResult)
    (early : tick < deadline) : observe deadline tick true result = .interrupted := by
  simp [observe, Nat.not_le.mpr early]

theorem output_requires_timely_valid_input (deadline tick : Nat) (signal : Bool)
    (result : InputResult) :
    observe deadline tick signal result = .accepted ↔
      tick < deadline ∧ signal = false ∧ result = .valid := by
  by_cases expired : deadline ≤ tick
  · simp [observe, expired, Nat.not_lt.mpr expired]
  · have early := Nat.lt_of_not_ge expired
    cases signal <;> cases result <;> simp [observe, expired, early]

theorem pending_input_never_hides_a_stop (deadline tick : Nat) (signal : Bool)
    (result : InputResult) (stopped : deadline ≤ tick ∨ signal = true) :
    observe deadline tick signal .pending = observe deadline tick signal result := by
  rcases stopped with expired | signalReady
  · simp [observe, expired]
  · by_cases expired : deadline ≤ tick <;> simp [observe, expired, signalReady]

private def waitForReader (deadline tick : Nat) (signal : Bool) (result : InputResult) : Decision :=
  if result = .pending then .waiting else observe deadline tick signal result

example : waitForReader 10 10 false .pending ≠ observe 10 10 false .pending := by decide
example : waitForReader 10 3 true .pending ≠ observe 10 3 true .pending := by decide

end HoiminOracle.ReduceInputStop
