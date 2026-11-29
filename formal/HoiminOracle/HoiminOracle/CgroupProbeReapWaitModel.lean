namespace HoiminOracle.CgroupProbeReapWait

inductive Signal where
  | sent | gone | denied
  deriving DecidableEq

inductive Observation where
  | running | reaped | unwaitable | failed
  deriving DecidableEq

inductive Decision where
  | continueWaiting | settled | timedOut | waitFailed | signalFailed
  deriving DecidableEq

def afterObservation (signal : Signal) (remainingMs : Nat) : Observation → Decision
  | .reaped | .unwaitable => .settled
  | .failed => if signal = .denied then .signalFailed else .waitFailed
  | .running =>
    if remainingMs > 0 then .continueWaiting
    else if signal = .denied then .signalFailed else .timedOut

inductive Wait where
  | expired | descriptor (limitMs : Nat) | pause (delayMs : Nat)
  deriving DecidableEq

def nextWait (descriptor : Bool) (remainingMs : Nat) : Wait :=
  if remainingMs = 0 then .expired
  else if descriptor then .descriptor remainingMs
  else .pause (min 5 remainingMs)

inductive Wake where
  | readable | timeout | interrupted | unavailable

inductive Next where
  | confirm | retryDescriptor | fallback

def afterWake : Wake → Next
  | .readable | .timeout => .confirm
  | .interrupted => .retryDescriptor
  | .unavailable => .fallback

theorem confirmed_reap_settles_even_if_signal_failed (signal : Signal) (remainingMs : Nat) :
    afterObservation signal remainingMs .reaped = .settled ∧
    afterObservation signal remainingMs .unwaitable = .settled := by
  exact ⟨rfl, rfl⟩

theorem settled_requires_terminal_observation (signal : Signal) (remainingMs : Nat)
    (observation : Observation) (settled : afterObservation signal remainingMs observation = .settled) :
    observation = .reaped ∨ observation = .unwaitable := by
  cases remainingMs <;> cases signal <;> cases observation <;> simp_all [afterObservation]

theorem absent_signal_target_preserves_the_wait_failure (remainingMs : Nat) :
    afterObservation .gone remainingMs .failed = .waitFailed ∧
    afterObservation .gone 0 .running = .timedOut := by
  exact ⟨rfl, rfl⟩

theorem denied_signal_takes_precedence_over_failed_reap (remainingMs : Nat) :
    afterObservation .denied remainingMs .failed = .signalFailed ∧
    afterObservation .denied 0 .running = .signalFailed := by
  exact ⟨rfl, rfl⟩

theorem expired_budget_prevents_waiting (descriptor : Bool) : nextWait descriptor 0 = .expired := by
  simp [nextWait]

theorem pinned_descriptor_gets_only_the_remaining_time (remainingMs : Nat)
    (left : remainingMs ≠ 0) : nextWait true remainingMs = .descriptor remainingMs := by
  simp [nextWait, left]

theorem fallback_pause_fits_budget (descriptor : Bool) (remainingMs delayMs : Nat)
    (waited : nextWait descriptor remainingMs = .pause delayMs) :
    delayMs ≤ remainingMs ∧ delayMs ≤ 5 := by
  by_cases expired : remainingMs = 0
  · simp [nextWait, expired] at waited
  · cases descriptor <;> simp [nextWait, expired] at waited
    subst delayMs
    exact ⟨Nat.min_le_right _ _, Nat.min_le_left _ _⟩

example : afterWake .readable = .confirm := rfl
example : afterWake .timeout = .confirm := rfl
example : afterWake .interrupted = .retryDescriptor := rfl
example : nextWait false 3 ≠ .pause 5 := by decide

end HoiminOracle.CgroupProbeReapWait
