namespace HoiminOracle.ProcessUnattachedReap

inductive Wait | reaped | failed | expired
  deriving DecidableEq

inductive Diagnostic | attachment | signal | waitError | waitTimeout | disposal
  deriving DecidableEq

structure Outcome where
  rootReaped : Bool
  allReaped : Bool
  diagnostics : List Diagnostic
  deriving DecidableEq

def finish (signalFailed : Bool) (wait : Wait) (disposalFailed : Bool) : Outcome :=
  let signalErrors := if signalFailed then [.signal] else []
  let waitErrors := match wait with
    | .reaped => []
    | .failed => [.waitError]
    | .expired => [.waitTimeout]
  let disposalErrors := if disposalFailed then [.disposal] else []
  ⟨decide (wait = .reaped), decide (wait = .reaped) && !disposalFailed,
    .attachment :: signalErrors ++ waitErrors ++ disposalErrors⟩

theorem attachment_error_is_always_first (signalFailed : Bool) (wait : Wait)
    (disposalFailed : Bool) :
    (finish signalFailed wait disposalFailed).diagnostics.head? = some .attachment := rfl

theorem completed_wait_and_disposal_are_required (signalFailed : Bool) (wait : Wait)
    (disposalFailed : Bool) :
    (finish signalFailed wait disposalFailed).allReaped = true ↔
      wait = .reaped ∧ disposalFailed = false := by
  simp [finish, Bool.and_eq_true]

theorem failed_signal_does_not_invalidate_a_successful_wait (disposalFailed : Bool) :
    (finish true .reaped disposalFailed).rootReaped = true := rfl

theorem all_cleanup_errors_follow_attachment_in_operation_order :
    (finish true .failed true).diagnostics = [.attachment, .signal, .waitError, .disposal] :=
  rfl

end HoiminOracle.ProcessUnattachedReap
