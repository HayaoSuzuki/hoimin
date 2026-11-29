namespace HoiminOracle.ProcessReapedRetry

inductive Retry | cleared | unsettled | failed
  deriving DecidableEq

inductive Probe | absent | present | failed
  deriving DecidableEq

inductive Diagnostic | classification | termination
  deriving DecidableEq

structure Outcome where
  primary : Diagnostic
  probed : Bool
  reaped : Bool
  retryFailed : Bool
  probeFailed : Bool
  deriving DecidableEq

def afterInitialFailure (classifyFailed : Bool) (retry : Retry) (probe : Probe) : Outcome :=
  let probed := decide (retry ≠ .cleared)
  ⟨if classifyFailed then .classification else .termination,
    probed, decide (retry = .cleared) || (probed && decide (probe = .absent)),
    decide (retry = .failed), probed && decide (probe = .failed)⟩

theorem classification_has_priority (retry : Retry) (probe : Probe) :
    (afterInitialFailure true retry probe).primary = .classification := rfl

theorem successful_retry_is_sufficient (classifyFailed : Bool) (probe : Probe) :
    (afterInitialFailure classifyFailed .cleared probe).reaped = true ∧
    (afterInitialFailure classifyFailed .cleared probe).probed = false :=
  ⟨rfl, rfl⟩

theorem absence_is_required_after_an_unsettled_retry (classifyFailed : Bool)
    (retry : Retry) (probe : Probe) (unsettled : retry ≠ .cleared) :
    (afterInitialFailure classifyFailed retry probe).reaped = true ↔ probe = .absent := by
  simp [afterInitialFailure, unsettled]

theorem evidence_and_retry_diagnostic_can_coexist :
    afterInitialFailure false .failed .absent = ⟨.termination, true, true, true, false⟩ :=
  rfl

end HoiminOracle.ProcessReapedRetry
