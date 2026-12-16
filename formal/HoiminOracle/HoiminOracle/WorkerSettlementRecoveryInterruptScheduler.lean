import HoiminOracle.WorkerSettlementRecoveryInterruptPolicy

namespace HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler

-- A serial request can complete inside the shutdown grace. The scheduler
-- submits that completion first and carries the observed stop into the
-- following iteration. Subsequent iterations already have stop_signalled.
abbrev Queue := Option Team.Cause

structure Poll where
  monitor : Bool := false
  cancel : Bool := false
  deadline : Bool := false
  failed : Bool := false
  deriving Repr, DecidableEq

-- Model one decision at the dispatch boundary. The final pre-cleanup
-- sample is handled by Late, outside this loop. A timeout without a
-- completion truncates the history and supplies no machine event.
def priority (stopping : Bool) (q : Queue) (sent : Bool) (p : Poll) : Queue :=
  match q with
  | some cause => some cause
  | none =>
    if !sent && p.monitor then some .disk
    else if !stopping && p.cancel then some .cancel
    else if !stopping && p.deadline then some .deadline
    else none

def completion (stage : Stage) (failed : Bool) : Input :=
  if failed then
    match stage with
    | .verify .. => .fail
    | _ => .delivery
  else .ack

def select (q : Queue) (s : State) (p : Poll) : Event :=
  match priority true q s.disk p with
  | some cause => .stop cause
  | none => .reply (completion s.stage p.failed)

def schedule : Queue → State → List Poll → Option (State × List Event)
  | _, s, [] => some (s, [])
  | q, s, p :: ps => do
    let event := select q s p
    let u ← step s event
    let (t, es) ← schedule none u ps
    return (t, event :: es)

variable {q : Queue} {s t : State} {ps : List Poll} {es : List Event}

theorem queued (c : Team.Cause) (s : State) (p : Poll) :
    select (some c) s p = .stop c := rfl

theorem masked (s : State) (p : Poll) :
    select none s p = select none s { p with cancel := false, deadline := false } := by
  simp [select, priority]

theorem fresh (s : State) (p : Poll) : Policy.allowed s (select none s p) = true := by
  rcases s with ⟨stage, sent, cancelled⟩
  rcases p with ⟨monitor, _, _, failed⟩
  cases sent <;> cases monitor <;> cases failed <;> cases stage <;> rfl

theorem projection (ok : schedule q s ps = some (t, es)) :
    run s es = some t ∧ es.length = ps.length ∧
    (q = none → Policy.accepts s es = true) := by
  induction ps generalizing q s es with
  | nil => cases ok; exact ⟨rfl, rfl, fun _ => rfl⟩
  | cons p ps ih =>
    simp only [schedule, bind, Option.bind_eq_some_iff, pure, Option.some.injEq] at ok
    obtain ⟨u, first, ⟨v, rest⟩, tail, eq⟩ := ok
    cases eq
    obtain ⟨ran, size, accepted⟩ := ih tail
    refine ⟨?_, by simp [size], ?_⟩
    · rw [run, first]; exact ran
    · intro empty
      subst q
      simp [Policy.accepts, first, fresh, accepted rfl]

-- A queue can invalidate the stricter policy before the first reply.
-- The smallest persistence example has a single finish left to deliver.
theorem queued_counterexample (c : Team.Cause) (nonDisk : c ≠ .disk) :
    let s := initial .effect 1
    let ps : List Poll := [{ monitor := true }]
    ∃ t es, schedule (some c) s ps = some (t, es) ∧ es = [.stop c] ∧
      t.stage = s.stage ∧ Policy.accepts s es = false := by
  cases c <;> first | contradiction | exact ⟨_, _, rfl, rfl, rfl, rfl⟩

end HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler
