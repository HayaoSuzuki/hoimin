import HoiminOracle.WorkerSettlementRecoveryInterruptScheduler

namespace HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.Grace

-- Elapsed ticks with representable addition. For cancellation, observed
-- is the first recorded request time, not the time it was polled.
structure Window where
  cause : Team.Cause
  due : Nat
  deriving Repr, DecidableEq

def window (stop : Team.Cause) (deadline observed grace : Nat) : Window :=
  match stop with
  | .deadline => ⟨.deadline, deadline + grace⟩
  | .cancel => if observed < deadline then ⟨.cancel, observed + grace⟩
               else ⟨.deadline, deadline + grace⟩
  | .disk => ⟨.disk, observed + grace⟩

theorem cancel_limit (deadline observed grace : Nat) :
    (window .cancel deadline observed grace).due = min deadline observed + grace := by
  simp [window]
  split <;> simp <;> omega

-- The cancellation wins selection even when it cannot extend the budget.
theorem late_cancel {deadline observed : Nat} (late : deadline ≤ observed) (grace : Nat) :
    priority false none false { cancel := true, deadline := true } = some .cancel ∧
    window .cancel deadline observed grace = window .deadline deadline observed grace := by
  exact ⟨rfl, by simp [window, Nat.not_lt.mpr late]⟩

-- A failed serial save or candidate write has no target.cancelled
-- exception. 'none' means the wait timed out. A ready result still
-- requires a fresh clock reading strictly before the cutoff.
def admit (stop : Team.Cause) (w : Window) (completed : Option Nat)
    (s : State) : Except Window (State × Queue) :=
  match completed with
  | some now => if now < w.due then .ok (s, some stop) else .error w
  | none => .error w

theorem cutoff (stop : Team.Cause) (w : Window) (s : State) :
    admit stop w none s = .error w ∧ admit stop w (some w.due) s = .error w := by
  simp [admit]

theorem expires (stop : Team.Cause) (w : Window) (s : State) {now : Nat}
    (late : w.due ≤ now) : admit stop w (some now) s = .error w := by
  simp [admit, Nat.not_lt.mpr late]

theorem first_event {stop : Team.Cause} {w : Window} {completed : Option Nat}
    {s u t : State} {q : Queue} {p : Poll} {ps : List Poll} {es : List Event}
    (ready : admit stop w completed s = .ok (u, q))
    (ran : schedule q u (p :: ps) = some (t, es)) :
    (∃ now, completed = some now ∧ now < w.due) ∧ u = s ∧
    ∃ v rest, es = .stop stop :: rest ∧ step s (.stop stop) = some v ∧
      run v rest = some t ∧ Policy.accepts v rest = true := by
  cases completed with
  | none => cases ready
  | some now =>
    unfold admit at ready
    simp only at ready
    split at ready
    next before =>
      cases ready
      simp only [schedule, bind, Option.bind_eq_some_iff, pure, Option.some.injEq, queued] at ran
      obtain ⟨v, first, ⟨_, rest⟩, tail, eq⟩ := ran
      cases eq
      obtain ⟨valid, _, accepted⟩ := projection tail
      exact ⟨⟨now, rfl, before⟩, rfl, v, rest, rfl, first, valid, accepted rfl⟩
    next => cases ready

end HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.Grace
