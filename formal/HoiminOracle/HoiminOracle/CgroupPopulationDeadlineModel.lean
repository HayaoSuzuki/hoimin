namespace HoiminOracle.CgroupPopulationDeadline

inductive Work where
  | kernel | group | enumerate | members | inspect | pause
  deriving DecidableEq

inductive Admission where
  | timedOut | start | sleep (delayMs : Nat)
  deriving DecidableEq

def pollIntervalMs : Nat := 10

def admit (work : Work) (remainingMs : Nat) : Admission :=
  if remainingMs = 0 then .timedOut
  else if work = .pause then .sleep (min pollIntervalMs remainingMs)
  else .start

def legacy (work : Work) (remainingMs : Nat) : Admission :=
  if work = .pause then
    if remainingMs = 0 then .timedOut else .sleep pollIntervalMs
  else .start

def retry (previous : Admission) (work : Work) (newBudgetMs : Nat) : Option Admission :=
  if previous = .timedOut then some (admit work newBudgetMs) else none

theorem expired_budget_blocks_every_operation (work : Work) : admit work 0 = .timedOut := by
  simp [admit]

theorem time_left_admits_non_waiting_work (work : Work) (notPause : work ≠ .pause)
    (remainingMs : Nat) (left : remainingMs ≠ 0) : admit work remainingMs = .start := by
  simp [admit, notPause, left]

theorem requested_sleep_fits_budget (remainingMs delayMs : Nat)
    (admitted : admit .pause remainingMs = .sleep delayMs) :
    delayMs ≤ remainingMs ∧ delayMs ≤ pollIntervalMs := by
  by_cases expired : remainingMs = 0
  · simp [admit, expired] at admitted
  · simp [admit, expired] at admitted
    subst delayMs
    exact ⟨Nat.min_le_right _ _, Nat.min_le_left _ _⟩

theorem timeout_keeps_fresh_budget_available (work : Work) (newBudgetMs : Nat) :
    retry (admit work 0) work newBudgetMs = some (admit work newBudgetMs) := by
  simp [retry, expired_budget_blocks_every_operation]

example : legacy .enumerate 0 ≠ admit .enumerate 0 := by decide
example : legacy .pause 3 ≠ admit .pause 3 := by decide

inductive PathProbe where
  | exists | absent | unreadable
  deriving DecidableEq

inductive MissingFileOutcome where
  | timedOut | fileMissing | vanished | unreadable
  deriving DecidableEq

def confirmMissingFile (remainingMs : Nat) (probe : PathProbe) : MissingFileOutcome :=
  if remainingMs = 0 then .timedOut else
    match probe with
    | .exists => .fileMissing
    | .absent => .vanished
    | .unreadable => .unreadable

theorem an_expired_missing_file_check_cannot_claim_absence (probe : PathProbe) :
    confirmMissingFile 0 probe = .timedOut := rfl

theorem a_missing_file_only_confirms_removal_after_an_admitted_absence_probe
    (remainingMs : Nat) (probe : PathProbe) :
    confirmMissingFile remainingMs probe = .vanished ↔ remainingMs ≠ 0 ∧ probe = .absent := by
  by_cases expired : remainingMs = 0 <;> cases probe <;> simp [confirmMissingFile, expired]

theorem an_admitted_probe_failure_remains_visible (remainingMs : Nat) (left : remainingMs ≠ 0) :
    confirmMissingFile remainingMs .unreadable = .unreadable := by
  simp [confirmMissingFile, left]

end HoiminOracle.CgroupPopulationDeadline
