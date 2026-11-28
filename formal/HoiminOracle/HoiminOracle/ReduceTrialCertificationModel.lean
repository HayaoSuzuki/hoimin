import HoiminOracle.ReduceSpecProofs

namespace HoiminOracle.ReduceSpec

/-- The report includes the evidence check and its admission before the deadline. -/
def trialCertified (ctx : Context) (deadline : Nat) (p : Proposal) : Bool :=
  certifies ctx p && decide (p.completedAt < deadline)

theorem trial_certified_iff (ctx : Context) (deadline : Nat) (p : Proposal) :
    trialCertified ctx deadline p = true ↔ Certified ctx p ∧ p.completedAt < deadline := by
  simp [trialCertified, certifies]

theorem late_trial_preserves_best (ctx : Context) (s : State) (p : Proposal)
    (late : s.deadline ≤ p.completedAt) :
    trialCertified ctx s.deadline p = false ∧
      (step ctx s { tick := p.completedAt, proposal := some p }).best = s.best := by
  exact ⟨by simp [trialCertified, Nat.not_lt.mpr late], deadline_no_publish ctx s _ late⟩

theorem certified_trial_becomes_best (ctx : Context) (s : State) (p : Proposal)
    (active : s.stopped = false) (monotonic : s.now ≤ p.completedAt)
    (faster : ∀ old, s.best = some old → median p.exploration < median old.exploration)
    (reported : trialCertified ctx s.deadline p = true) :
    (step ctx s { tick := p.completedAt, proposal := some p }).best = some p := by
  obtain ⟨evidence, onTime⟩ := (trial_certified_iff ctx s.deadline p).mp reported
  have picked : chooseBest s.best p = some p := by
    cases prior : s.best with
    | none => simp [chooseBest]
    | some old => simp [chooseBest, faster old prior]
  simp [step, active, evidence.1, evidence.2.2.2.2.2.1, evidence, Nat.not_lt.mpr monotonic,
    Nat.not_le.mpr onTime, picked]

theorem evidence_only_misreports_at_deadline (ctx : Context) (p : Proposal)
    (evidence : Certified ctx p) :
    certifies ctx p ≠ trialCertified ctx p.completedAt p := by
  simp [trialCertified, certifies, evidence]

end HoiminOracle.ReduceSpec
