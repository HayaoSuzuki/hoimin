import HoiminOracle.BudgetOverlap
import HoiminOracle.CompletionRefinement

namespace HoiminOracle.TopBudgetProjection.Gate.Overlap.Completions

open HoiminOracle.Completion (Ledger Journal Slot Command Represents Result)

-- Relative to the baseline report, IDs +1, +2 and +3 are the reset,
-- observation and optional warning. The successor analysis or finalization
-- request lies outside the ledger slice and receives its next free ID.
def baseline (s : State) : Slot :=
  if s.emitted then .done else
    match s.gate with
    | .stopped .baselineFailure _ => .done
    | .stopped _ _ => .retired
    | _ => .pending .output

def closed : Stop → Slot
  | .failure => .done
  | _ => .retired

def observation : Gate.State → Slot
  | .observing => .pending .budget
  | .stopped reason none => closed reason
  | _ => .done

def warning : Gate.State → Slot
  | .warning _ => .pending .output
  | .stopped reason (some _) => closed reason
  | .analyzing _ true => .done
  | _ => .unknown

def tracks (base : Nat) (s : State) (j : Journal) : Bool :=
  j.slot base == baseline s && j.slot (base + 1) == .done &&
  j.slot (base + 2) == observation s.gate && j.slot (base + 3) == warning s.gate &&
  j.next == base + (if warning s.gate == .unknown then 3 else 4)

def replyResult : Gate.Reply → Result
  | .accepted => .ok
  | .duplicate => .duplicate
  | .late => .retired

-- Success callbacks use distinct IDs even when both are OutputEmitted.
-- Stop commands are administrative or effect failures, handled separately.
def callback (base : Nat) : Event → Option (Nat × HoiminOracle.Completion.Reply)
  | .output => some (base, .success .output)
  | .budget (.observe _) => some (base + 2, .success .budget)
  | .budget .ack => some (base + 3, .success .output)
  | .budget (.stop _) => none

theorem callback_agreement {i : Input} {s t : State} {e : Event} {reply : Gate.Reply}
    {base id : Nat} {r : HoiminOracle.Completion.Reply} {l : Ledger} {j : Journal}
    (valid : Represents l j) (matchesState : tracks base s j = true)
    (ran : step i s e = some (t, reply)) (cb : callback base e = some (id, r)) :
    l.classify id r = replyResult reply := by
  simp only [tracks, Bool.and_eq_true, beq_iff_eq] at matchesState
  obtain ⟨⟨⟨⟨out, _⟩, obs⟩, ack⟩, _⟩ := matchesState
  rw [valid.classify]
  cases e with
  | output =>
    cases cb
    simp only [step, Option.some.injEq, Prod.mk.injEq] at ran
    rw [← ran.2, Journal.classify, out]
    simp only [baseline, State.outputReply]
    cases s.emitted
    · cases s.gate with
      | stopped reason _ => cases reason <;> rfl
      | _ => rfl
    · rfl
  | budget input =>
    have projected := (project_budget ran).1
    generalize t.gate = dest at projected
    cases input with
    | stop _ => contradiction
    | observe n =>
      cases cb
      rw [Journal.classify, obs]
      cases h : s.gate with
      | stopped reason seen =>
        rw [h] at projected
        cases seen <;> cases reason <;> cases projected <;> rfl
      | _ => rw [h] at projected <;> cases projected <;> rfl
    | ack =>
      cases cb
      rw [Journal.classify, ack]
      cases h : s.gate with
      | stopped reason seen =>
        rw [h] at projected
        cases seen <;> cases reason <;> cases projected <;> rfl
      | analyzing n warned =>
        rw [h] at projected
        cases warned <;> cases projected <;> rfl
      | _ => rw [h] at projected <;> cases projected <;> rfl

end HoiminOracle.TopBudgetProjection.Gate.Overlap.Completions
