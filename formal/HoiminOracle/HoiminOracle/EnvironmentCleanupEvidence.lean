import HoiminOracle.EnvironmentDisposalDelivery
import HoiminOracle.ProcessOutputProofs
import HoiminOracle.EnvironmentDisposalModel

namespace HoiminOracle.EnvironmentDisposal.Cleanup

open ProcessOutput (Drain)

-- A known hook termination preserves an incomplete receipt. The
-- collector's join separately contributes to workspace quiescence.
def output (d : Drain) : Output :=
  match d.outcome with
  | .complete => .complete
  | .failed => .failed
  | .closeTimedOut => .closeTimeout

def receipt (t : Termination) (d : Drain) :=
  combine (.hook .destroy) t (output d)

theorem unconfirmed (t : Termination) (d : Drain) (late : d.outcome = .closeTimedOut) :
    receipt t d = some ⟨t, false⟩ ∧ observe (.terminal ⟨t, false⟩) = some (.unconfirmed ⟨t, false⟩) := by
  cases t <;> simp [receipt, output, late, combine, observe]

-- Assume that process, measurement and monitor joins are proven and no
-- additional drains intervene between the two finalization observations.
def reasons (prior : Bool) (ds : List Drain) : Nat :=
  let joined := ds.foldl Drain.record prior
  deferrals (!joined) (!joined)

theorem no_deferral (prior : Bool) (ds : List Drain) :
    reasons prior ds = 0 ↔ prior ∧ ∀ d ∈ ds, d.collector ≠ .closeTimedOut := by
  rw [← ProcessOutput.all_collectors_joined]
  simp [reasons, single_reason]

def heldPipes (joined : Bool) : Drain :=
  ⟨.closeTimedOut, .closeTimedOut, if joined then .complete else .closeTimedOut⟩

theorem same_issue (a b : Bool) (t : Termination) :
    receipt t (heldPipes a) = receipt t (heldPipes b) := by
  cases a <;> cases b <;> rfl

theorem paired (a b : Bool) :
    reasons true [heldPipes a, heldPipes b] = if a && b then 0 else 1 := by
  cases a <;> cases b <;> rfl

-- Even all receipts together cannot determine the cleanup decision.
theorem indistinguishable (t : Termination) :
    ¬ ∃ f : List (Option Outcome) → Nat, ∀ a b : Bool,
      f ([heldPipes a, heldPipes b].map (receipt t)) =
        reasons true [heldPipes a, heldPipes b] := by
  rintro ⟨f, h⟩
  have good := h true true
  have lost := h true false
  simp only [List.map_cons, List.map_nil, same_issue false true] at good lost
  exact Nat.zero_ne_one (good.symm.trans lost)

end HoiminOracle.EnvironmentDisposal.Cleanup
