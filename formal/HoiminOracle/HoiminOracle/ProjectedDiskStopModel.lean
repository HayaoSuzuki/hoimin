namespace HoiminOracle.ProjectedDiskStop

inductive Failure where
  | ownedProjection (message : String)
  | reserveProjection (message : String)
  | ordinary (message : String)
  deriving DecidableEq

inductive Primary where
  | measured (owned available : Nat)
  | projected (failure : Failure)
  deriving DecidableEq

def Primary.observation : Primary → Option (Nat × Nat)
  | .measured owned available => some (owned, available)
  | .projected _ => none

structure Report where
  primary : Primary
  secondary : List Failure
  deriving DecidableEq

def record (failure : Failure) : Option Report → Option Report
  | none =>
    match failure with
    | .ownedProjection _ | .reserveProjection _ => some ⟨.projected failure, []⟩
    | .ordinary _ => none
  | some report =>
    if report.primary = .projected failure ∨ failure ∈ report.secondary then some report
    else some { report with secondary := report.secondary ++ [failure] }

theorem owned_projection_is_reported_without_observation (message : String) :
    (record (.ownedProjection message) none).map (fun r => r.primary.observation) =
      some none := rfl

theorem reserve_projection_is_reported_without_observation (message : String) :
    (record (.reserveProjection message) none).map (fun r => r.primary.observation) =
      some none := rfl

theorem accepted_failure_preserves_existing_primary (failure : Failure) (report : Report) :
    (record failure (some report)).map Report.primary = some report.primary := by
  simp only [record]
  split <;> rfl

theorem repeated_failure_does_not_change_evidence (failure : Failure) (report : Report) :
    record failure (record failure (some report)) = record failure (some report) := by
  by_cases recorded : report.primary = .projected failure ∨ failure ∈ report.secondary
  · simp [record, recorded]
  · simp [record, recorded]

end HoiminOracle.ProjectedDiskStop
