namespace HoiminOracle.ProcessTerminationRecovery

inductive TreeEvidence | absent | unknown | probeFailed
  deriving DecidableEq

structure Evidence where
  rootReaped : Bool
  tree : TreeEvidence
  supervisorDisposed : Bool
  deriving DecidableEq

structure Outcome where
  terminationFailed : Bool
  allReaped : Bool
  deriving DecidableEq

def reportAfterFailedSignal (evidence : Evidence) : Outcome :=
  ⟨true, evidence.rootReaped && decide (evidence.tree = .absent) && evidence.supervisorDisposed⟩

theorem initial_error_survives_every_recovery (evidence : Evidence) :
    (reportAfterFailedSignal evidence).terminationFailed = true := rfl

theorem cleanup_is_proven_iff_root_and_tree_are_gone_and_disposal_succeeds (evidence : Evidence) :
    (reportAfterFailedSignal evidence).allReaped = true ↔
      evidence.rootReaped = true ∧ evidence.tree = .absent ∧
      evidence.supervisorDisposed = true := by
  simp [reportAfterFailedSignal, Bool.and_eq_true, and_assoc]

theorem failed_signal_does_not_discard_later_proof :
    reportAfterFailedSignal ⟨true, .absent, true⟩ = ⟨true, true⟩ := by decide

end HoiminOracle.ProcessTerminationRecovery
