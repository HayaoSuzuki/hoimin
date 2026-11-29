namespace HoiminOracle.ProcessCloseCutoff

structure Evidence where
  reaped : Bool
  outputJoined : Bool

structure Attempt where
  submit : Nat
  start : Nat
  cutoff : Nat
  waiting : Bool
  evidence : Evidence

inductive Close | closed | expired | cancelled
  deriving DecidableEq

def outcome (attempt : Attempt) : Close :=
  if attempt.cutoff ≤ attempt.submit then .expired
  else if !attempt.waiting then .cancelled
  else if attempt.cutoff ≤ attempt.start then .expired else .closed

def report (attempt : Attempt) : Evidence × Close := (attempt.evidence, outcome attempt)

theorem starts_only_when_funded_and_waited_for (attempt : Attempt)
    (closed : (report attempt).2 = .closed) :
    attempt.submit < attempt.cutoff ∧ attempt.start < attempt.cutoff ∧ attempt.waiting = true := by
  simp [report, outcome] at closed
  split at closed
  · contradiction
  · rename_i submitted
    split at closed
    · contradiction
    · rename_i waiting
      split at closed
      · contradiction
      · rename_i started
        exact ⟨Nat.lt_of_not_ge submitted, Nat.lt_of_not_ge started, by simpa using waiting⟩

theorem reports_the_original_drain_evidence (attempt : Attempt) :
    (report attempt).1 = attempt.evidence := rfl

example : outcome ⟨0, 3, 3, true, ⟨true, true⟩⟩ = .expired := by decide

/-- The operation owns the permit. A waiter timing out does not release it. -/
def tryClose (held : Bool) (now cutoff : Nat) : Bool × Bool :=
  if held ∨ cutoff ≤ now then (held, false) else (true, true)

theorem held_permit_prevents_retry (now cutoff : Nat) :
    tryClose true now cutoff = (true, false) := by simp [tryClose]

theorem freed_permit_before_cutoff_admits_retry (now cutoff : Nat) (funded : now < cutoff) :
    tryClose false now cutoff = (true, true) := by simp [tryClose, Nat.not_le_of_gt funded]

theorem freed_permit_at_cutoff_rejects_retry (cutoff : Nat) :
    tryClose false cutoff cutoff = (false, false) := by simp [tryClose]

end HoiminOracle.ProcessCloseCutoff
