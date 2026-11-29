namespace HoiminOracle.CgroupScanConfirmation

inductive Evidence where
  | expired | empty | populated | unreadable
  deriving DecidableEq

inductive Result where
  | keepChecking | settled | scanFailed | bothFailed
  deriving DecidableEq

def assess (scanFailed : Bool) (evidence : Evidence) : Result :=
  if scanFailed then match evidence with
    | .empty => .settled
    | .unreadable => .bothFailed
    | .populated | .expired => .scanFailed
  else .keepChecking

def attemptsRead (scanFailed : Bool) (evidence : Evidence) : Bool :=
  scanFailed && decide (evidence ≠ .expired)

theorem clean_scan_leaves_normal_population_check (evidence : Evidence) :
    assess false evidence = .keepChecking ∧ attemptsRead false evidence = false := by
  exact ⟨rfl, rfl⟩

theorem empty_evidence_supersedes_scan_error : assess true .empty = .settled := rfl

theorem settled_requires_an_empty_observation (failed : Bool) (evidence : Evidence)
    (settled : assess failed evidence = .settled) :
    evidence = .empty ∧ attemptsRead failed evidence = true := by
  cases failed <;> cases evidence <;> simp_all [assess, attemptsRead]

theorem expiry_preserves_scan_error_without_an_inspection :
    assess true .expired = .scanFailed ∧ attemptsRead true .expired = false := by decide

theorem populated_cgroup_preserves_scan_error : assess true .populated = .scanFailed := rfl

theorem failed_recheck_keeps_both_errors : assess true .unreadable = .bothFailed := rfl

example : assess true .empty ≠ .scanFailed := by decide

end HoiminOracle.CgroupScanConfirmation
