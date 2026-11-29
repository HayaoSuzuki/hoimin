namespace HoiminOracle.ProcessRootWait

inductive Wait | reaped | failed | expired
  deriving DecidableEq

inductive Diagnostic | none | waitError | signalError | timeout
  deriving DecidableEq

structure Outcome where
  retried : Bool
  reaped : Bool
  diagnostic : Diagnostic
  deriving DecidableEq

def finish (initial : Wait) (signalFailed : Bool) (last : Wait) : Outcome :=
  match initial with
  | .reaped => ⟨false, true, .none⟩
  | .failed => ⟨false, false, .waitError⟩
  | .expired =>
    let diagnostic := if signalFailed then .signalError else
      match last with
      | .reaped => .none
      | .failed => .waitError
      | .expired => .timeout
    ⟨true, decide (last = .reaped), diagnostic⟩

theorem retry_only_after_expiration (initial : Wait) (signalFailed : Bool) (last : Wait) :
    (finish initial signalFailed last).retried = true ↔ initial = .expired := by
  cases initial <;> simp [finish]

theorem successful_wait_is_the_only_reap_evidence (initial : Wait) (signalFailed : Bool)
    (last : Wait) : (finish initial signalFailed last).reaped = true ↔
      initial = .reaped ∨ (initial = .expired ∧ last = .reaped) := by
  cases initial <;> simp [finish]

theorem signal_failure_remains_primary (last : Wait) :
    (finish .expired true last).diagnostic = .signalError := rfl

theorem reaping_succeeds_even_if_earlier_signal_failed :
    finish .expired true .reaped = ⟨true, true, .signalError⟩ := by decide

end HoiminOracle.ProcessRootWait
