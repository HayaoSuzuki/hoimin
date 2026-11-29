namespace HoiminOracle.WindowsRootStartup

inductive Outcome where
  | attached | runFailed | nestedFailed | registerFailed
  | resumeFailed | alreadyRunnable | stillSuspended
  deriving DecidableEq

structure Startup where
  retained : Bool
  resumeCalled : Bool
  outcome : Outcome
  deriving DecidableEq

def resumeFailure : Nat := 4294967295

def resumeOutcome (previousCount : Nat) : Outcome :=
  if previousCount = resumeFailure then .resumeFailed
  else if previousCount = 1 then .attached
  else if previousCount = 0 then .alreadyRunnable
  else .stillSuspended

def attach (outer nested exitHandle : Bool) (previousCount : Nat) : Startup :=
  if !outer then ⟨false, false, .runFailed⟩
  else if !nested then ⟨true, false, .nestedFailed⟩
  else if !exitHandle then ⟨true, false, .registerFailed⟩
  else ⟨true, true, resumeOutcome previousCount⟩

theorem registration_precedes_resume (outer nested exitHandle : Bool) (previousCount : Nat) :
    (attach outer nested exitHandle previousCount).resumeCalled = true ↔
      outer = true ∧ nested = true ∧ exitHandle = true := by
  cases outer <;> cases nested <;> cases exitHandle <;> simp [attach]

theorem successful_startup_releases_exactly_the_expected_hold
    (outer nested exitHandle : Bool) (previousCount : Nat) :
    (attach outer nested exitHandle previousCount).outcome = .attached ↔
      outer = true ∧ nested = true ∧ exitHandle = true ∧ previousCount = 1 := by
  cases outer <;> cases nested <;> cases exitHandle <;> simp [attach]
  unfold resumeOutcome
  split
  · subst previousCount
    decide
  · split
    · simp_all
    · split <;> simp_all

theorem assigning_the_run_job_retains_pid_identity (outer nested exitHandle : Bool)
    (previousCount : Nat) : (attach outer nested exitHandle previousCount).retained = outer := by
  cases outer <;> cases nested <;> cases exitHandle <;> simp [attach]

theorem a_nested_assignment_failure_precedes_a_registration_failure
    (exitHandle : Bool) (previousCount : Nat) :
    attach true false exitHandle previousCount = ⟨true, false, .nestedFailed⟩ := rfl

example : resumeOutcome 0 = .alreadyRunnable := rfl
example : resumeOutcome 2 = .stillSuspended := rfl
example : resumeOutcome resumeFailure = .resumeFailed := rfl

end HoiminOracle.WindowsRootStartup
