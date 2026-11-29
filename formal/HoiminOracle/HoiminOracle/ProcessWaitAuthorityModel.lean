namespace HoiminOracle.ProcessWaitAuthority

inductive Wait | noResult | reaped | externallyReaped | otherError
  deriving DecidableEq

inductive Check | owned | noChild | unavailable
  deriving DecidableEq

def mayRetry : Wait → Bool
  | .otherError => true
  | _ => false

def maySignalOnDrop (wait : Wait) (current : Check) : Bool :=
  match wait with
  | .reaped | .externallyReaped => false
  | .noResult | .otherError => decide (current = .owned)

def provesReap (wait : Wait) : Bool :=
  decide (wait = .reaped)

theorem externally_reaped_child_disallows_retry_and_drop_signal (current : Check) :
    mayRetry .externallyReaped = false ∧ maySignalOnDrop .externallyReaped current = false :=
  ⟨rfl, rfl⟩

theorem reporting_no_child_does_not_prove_reap : provesReap .externallyReaped = false := rfl

theorem drop_signal_requires_confirmed_current_ownership (wait : Wait) (current : Check)
    (allowed : maySignalOnDrop wait current = true) : current = .owned := by
  cases wait <;> simp_all [maySignalOnDrop]

end HoiminOracle.ProcessWaitAuthority
