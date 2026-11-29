namespace HoiminOracle.ProcessAttachmentCleanup

inductive Cleanup | cleared | active | failed
  deriving DecidableEq

structure Evidence where
  rootReaped : Bool
  supervisor : Cleanup
  disposed : Bool

def allReaped (evidence : Evidence) : Bool :=
  evidence.rootReaped && decide (evidence.supervisor = .cleared) && evidence.disposed

def reportsCleanupFailure (evidence : Evidence) : Bool :=
  decide (evidence.supervisor = .failed)

theorem reap_report_requires_all_observations (evidence : Evidence) :
    allReaped evidence = true ↔
      evidence.rootReaped = true ∧ evidence.supervisor = .cleared ∧ evidence.disposed = true := by
  simp [allReaped, Bool.and_eq_true, and_assoc]

theorem successful_destruction_cannot_supply_backend_evidence (cleanup : Cleanup)
    (unproven : cleanup ≠ .cleared) : allReaped ⟨true, cleanup, true⟩ = false := by
  simp [allReaped, unproven]

theorem failed_cleanup_is_reported_after_disposal (rootReaped disposed : Bool) :
    reportsCleanupFailure ⟨rootReaped, .failed, disposed⟩ = true := rfl

end HoiminOracle.ProcessAttachmentCleanup
