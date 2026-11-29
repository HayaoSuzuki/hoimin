namespace HoiminOracle.ProcessProbeCutoff

inductive Reply | absent | present | failed
  deriving DecidableEq

inductive Verdict | quiescent | unproven | error
  deriving DecidableEq

def probe (submitted started cutoff : Nat) (reply : Reply) : Verdict :=
  if cutoff ≤ submitted ∨ cutoff ≤ started then .unproven
  else match reply with
    | .absent => .quiescent
    | .present => .unproven
    | .failed => .error

theorem expired_queue_leaves_absence_unproven (submitted started cutoff : Nat) (reply : Reply)
    (expired : cutoff ≤ started) : probe submitted started cutoff reply = .unproven := by
  simp [probe, expired]

theorem absence_requires_admission (submitted started cutoff : Nat) (reply : Reply)
    (proven : probe submitted started cutoff reply = .quiescent) :
    submitted < cutoff ∧ started < cutoff ∧ reply = .absent := by
  by_cases expired : cutoff ≤ submitted ∨ cutoff ≤ started
  · simp [probe, expired] at proven
  · have admitted : submitted < cutoff ∧ started < cutoff := by omega
    cases reply <;> simp [probe, expired] at proven
    exact ⟨admitted.1, admitted.2, rfl⟩

theorem error_before_cutoff_is_retained (submitted started cutoff : Nat)
    (queued : submitted < cutoff) (began : started < cutoff) :
    probe submitted started cutoff .failed = .error := by
  simp [probe, Nat.not_le_of_gt queued, Nat.not_le_of_gt began]

example : probe 1 3 3 .failed = .unproven := by decide

end HoiminOracle.ProcessProbeCutoff
