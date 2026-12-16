import HoiminOracle.TopBudgetRefinement

namespace HoiminOracle.TopBudgetProjection.Gate

inductive Stop | cancel | deadline | failure | baselineFailure
  deriving Repr, DecidableEq

inductive Event | observe (nanos : Nat) | ack | stop (reason : Stop)
  deriving Repr, DecidableEq

inductive Reply | accepted | duplicate | late
  deriving Repr, DecidableEq

-- A stopped gate remembers whether a warning had already been issued.
-- Its two callbacks can still arrive even after finalization has started.
inductive State
  | observing
  | warning (remaining : Nat)
  | analyzing (remaining : Nat) (warned : Bool)
  | stopped (reason : Stop) (observed : Option Nat)
  deriving Repr, DecidableEq

def shortfall (i : Input) (n : Nat) : Bool := (project { i with remaining := n }).shortfall

-- Only failure of the budget request itself completes its ID. Failure of
-- the independent baseline output, cancellation and deadline retire it.
-- A callback for an earlier completed request is always a duplicate.
def rejected : Stop → Reply
  | .failure => .duplicate
  | .cancel | .deadline | .baselineFailure => .late

-- None means the command is outside the gate protocol, e.g. acknowledging
-- a warning that was never issued.
def step (i : Input) (s : State) (e : Event) : Option (State × Reply) :=
  match s, e with
  | .observing, .observe n =>
    some (if shortfall i n then .warning n else .analyzing n false, .accepted)
  | .observing, .stop reason => some (.stopped reason none, .accepted)
  | .warning n, .ack => some (.analyzing n true, .accepted)
  | .warning n, .stop reason => some (.stopped reason (some n), .accepted)
  | .stopped reason none, .observe _ | .stopped reason (some _), .ack =>
    some (s, rejected reason)
  | _, .observe _ | .analyzing _ true, .ack => some (s, .duplicate)
  | _, _ => none

-- Use the capacity from an existing projection even when the observed
-- remainder differs from the one that produced that projection.
theorem observation_boundary (i : Input) (n : Nat) :
    step i .observing (.observe n) =
      some (if n < (project i).projectedCapacity then .warning n else .analyzing n false,
        .accepted) := by
  have stable : shortfall i n = decide (n < (project i).projectedCapacity) := rfl
  simp [step, stable]

def State.valid (i : Input) : State → Prop
  | .observing | .stopped _ none => True
  | .warning n | .stopped _ (some n) => shortfall i n = true
  | .analyzing n warned => shortfall i n = warned

def State.accepted : State → List Event
  | .observing => []
  | .warning n | .analyzing n false => [.observe n]
  | .analyzing n true => [.observe n, .ack]
  | .stopped reason none => [.stop reason]
  | .stopped reason (some n) => [.observe n, .stop reason]

def record (events : List Event) (e : Event) : Reply → List Event
  | .accepted => events ++ [e]
  | .duplicate | .late => events

-- Record only accepted inputs, allowing arbitrarily many rejected callbacks
-- between them. Every constructor after start requires an actual transition.
inductive Reached (i : Input) : State → List Event → Prop
  | start : Reached i .observing []
  | next {s events e t reply} : Reached i s events → step i s e = some (t, reply) →
      Reached i t (record events e reply)

private theorem record_rejected (events : List Event) (e : Event) (reason : Stop) :
    record events e (rejected reason) = events := by cases reason <;> rfl

private theorem step_valid {i : Input} {s t : State} {e : Event} {reply : Reply}
    (valid : s.valid i) (ran : step i s e = some (t, reply)) :
    t.valid i ∧ record s.accepted e reply = t.accepted := by
  unfold step at ran
  split at ran
  · split at ran <;> cases ran <;> simp_all [State.valid, record, State.accepted]
  all_goals cases ran
  all_goals first | exact ⟨valid, rfl⟩ | exact ⟨valid, record_rejected _ _ _⟩

theorem Reached.invariant {i : Input} {s : State} {events : List Event}
    (path : Reached i s events) : s.valid i ∧ events = s.accepted := by
  induction path with
  | start => exact ⟨trivial, rfl⟩
  | next _ ran ih =>
    rw [ih.2]
    exact step_valid ih.1 ran

theorem rejected_unchanged {i : Input} {s t : State} {e : Event} {reply : Reply}
    (ran : step i s e = some (t, reply)) (refused : reply ≠ .accepted) : t = s := by
  unfold step at ran
  split at ran <;> cases ran <;> first | rfl | contradiction

-- Relate the analysis barrier to any result satisfying the translated
-- production contracts, including the separate is_shortfall observation.
theorem analysis_order {i : Input} {n : Nat} {warned : Bool} {events : List Event}
    (path : Reached i (.analyzing n warned) events)
    (positive : 0 < i.jobs) (maximum : i.durationMax = durationMax)
    (units : i.ticksPerSecond = ticksPerSecond) (r : Projection)
    (contract : Creusot.Satisfies { i with remaining := n } r) :
    warned = r.shortfall ∧
      events = if r.shortfall then [.observe n, .ack] else [.observe n] := by
  have eq := (Creusot.satisfies_iff { i with remaining := n } r positive maximum units).mp contract
  have decision : shortfall i n = warned := path.invariant.1
  rw [eq, path.invariant.2]
  change warned = shortfall i n ∧ _ = if shortfall i n then _ else _
  rw [decision]
  cases warned <;> exact ⟨rfl, rfl⟩

theorem stopped_stays_stopped {i : Input} {reason : Stop} {observed : Option Nat}
    {e : Event} {t : State} {reply : Reply}
    (ran : step i (.stopped reason observed) e = some (t, reply)) :
    t = .stopped reason observed ∧ reply ≠ .accepted := by
  cases observed <;> cases e <;> cases reason <;> cases ran <;> exact ⟨rfl, by decide⟩

end HoiminOracle.TopBudgetProjection.Gate
