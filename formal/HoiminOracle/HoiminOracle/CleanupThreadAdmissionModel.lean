namespace HoiminOracle.CleanupThreadAdmission

structure Admission where
  cutoff : Nat
  submittedAt : Nat
  startedAt : Nat
  waiterOpen : Bool

def maySpawn (trial : Admission) : Bool := decide (trial.submittedAt < trial.cutoff)

def mayRun (trial : Admission) : Bool :=
  maySpawn trial && trial.waiterOpen && decide (trial.startedAt < trial.cutoff)

theorem expired_budget_refuses_spawn (trial : Admission) (expired : trial.cutoff ≤ trial.submittedAt) :
    maySpawn trial = false := by
  simp [maySpawn, Nat.not_lt_of_ge expired]

theorem queued_job_cannot_start_at_cutoff (trial : Admission) (reached : trial.cutoff ≤ trial.startedAt) :
    mayRun trial = false := by
  simp [mayRun, Nat.not_lt_of_ge reached]

theorem cancelled_waiter_refuses_queued_job (trial : Admission) (closed : trial.waiterOpen = false) :
    mayRun trial = false := by
  simp [mayRun, closed]

theorem actual_execution_requires_both_admissions (trial : Admission) (ran : mayRun trial = true) :
    trial.submittedAt < trial.cutoff ∧ trial.startedAt < trial.cutoff ∧ trial.waiterOpen = true := by
  simpa [mayRun, maySpawn, and_assoc, and_left_comm, and_comm] using ran

end HoiminOracle.CleanupThreadAdmission
