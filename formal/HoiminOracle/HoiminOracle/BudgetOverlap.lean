import HoiminOracle.BaselineRestoration
import HoiminOracle.VerifyBudgetGate

namespace HoiminOracle.TopBudgetProjection.Gate.Overlap

-- An ordered reset can issue the budget observation while the baseline
-- output is still pending. Its ID differs from any later warning ID.
structure State where
  gate : Gate.State
  emitted : Bool
  deriving Repr, DecidableEq

inductive Event | output | budget (e : Gate.Event)
  deriving Repr, DecidableEq

def State.outputReply (s : State) : Reply :=
  if s.emitted then .duplicate else
    match s.gate with
    | .stopped .baselineFailure _ => .duplicate
    | .stopped _ _ => .late
    | _ => .accepted

def step (i : Input) (s : State) : Event → Option (State × Reply)
  | .output =>
    some (if s.outputReply == .accepted then { s with emitted := true } else s, s.outputReply)
  | .budget e => do
    if e == .stop .baselineFailure && s.outputReply != .accepted then none
    else
      let (g, r) ← Gate.step i s.gate e
      return ({ s with gate := g }, r)

-- Project an interleaving onto accepted budget commands. Restoration
-- decisions are preserved separately so reset cannot disappear at handoff.
def recordBudget (events : List Gate.Event) (e : Event) (reply : Reply) :=
  match e with
  | .output => events
  | .budget input => Gate.record events input reply

inductive Reached (i : Input) (before : List Restoration.Event) : State → List Gate.Event → Prop
  | handoff {emitted} : Restoration.Reached (.released emitted) before →
      Reached i before ⟨.observing, emitted⟩ []
  | next {s events e t reply} : Reached i before s events → step i s e = some (t, reply) →
      Reached i before t (recordBudget events e reply)

theorem output_preserves_gate {i : Input} {s t : State} {reply : Reply}
    (ran : step i s .output = some (t, reply)) : t.gate = s.gate := by
  simp only [step, Option.some.injEq, Prod.mk.injEq] at ran
  rw [← ran.1]
  split <;> rfl

private theorem project_budget {i : Input} {s t : State} {reply : Reply} {e : Gate.Event}
    (ran : step i s (.budget e) = some (t, reply)) :
    Gate.step i s.gate e = some (t.gate, reply) ∧ t.emitted = s.emitted := by
  simp only [step] at ran
  split at ran
  · contradiction
  cases h : Gate.step i s.gate e with
  | none => simp [h] at ran
  | some pair =>
    obtain ⟨g, r⟩ := pair
    simp [h] at ran
    obtain ⟨rfl, rfl⟩ := ran
    exact ⟨rfl, rfl⟩

theorem Reached.project {i : Input} {s : State} {before : List Restoration.Event}
    {events : List Gate.Event} (path : Reached i before s events) :
    before = [.reset] ∧ Gate.Reached i s.gate events := by
  induction path with
  | handoff h => exact ⟨h.invariant, .start⟩
  | @next s events e t reply _ ran ih =>
    refine ⟨ih.1, ?_⟩
    cases e with
    | output =>
      rw [output_preserves_gate ran]
      exact ih.2
    | budget _ => exact .next ih.2 (project_budget ran).1

-- There are at most two accepted budget inputs and one independent
-- baseline acknowledgement. Rejected callbacks need no further unfolding.
def State.rank (s : State) : Nat := s.gate.accepted.length + s.emitted.toNat

theorem rank_bound (s : State) : s.rank ≤ 3 := by
  have bound : s.gate.accepted.length ≤ 2 := by
    cases h : s.gate with
    | analyzing _ b => cases b <;> simp [Gate.State.accepted]
    | stopped _ n => cases n <;> simp [Gate.State.accepted]
    | _ => simp [Gate.State.accepted]
  unfold State.rank
  cases s.emitted <;> simp <;> omega

theorem progress {i : Input} {before : List Restoration.Event} {events : List Gate.Event}
    {s t : State} {e : Event} {reply : Reply} (path : Reached i before s events)
    (ran : step i s e = some (t, reply)) :
    if reply = .accepted then t.rank = s.rank + 1 else t = s := by
  cases e with
  | output =>
    simp only [step, Option.some.injEq, Prod.mk.injEq] at ran
    rw [← ran.1, ← ran.2]
    by_cases h : s.outputReply = .accepted
    · have b : s.emitted = false := by
        cases eq : s.emitted
        · rfl
        · simp [State.outputReply, eq] at h
      simp [h, State.rank, b]
    · simp [h]
  | budget input =>
    obtain ⟨projected, emitted⟩ := project_budget ran
    split
    · rename_i h
      subst reply
      have src := path.project.2.invariant.2
      have dst := (Reached.next path ran).project.2.invariant.2
      simp only [recordBudget, record] at dst
      rw [src] at dst
      simp [State.rank, ← dst, emitted, Nat.add_right_comm]
    · rename_i h
      have unchanged := Gate.rejected_unchanged projected h
      cases t
      cases s
      simp_all only

theorem analysis_order {i : Input} {n : Nat} {warned emitted : Bool}
    {before : List Restoration.Event} {events : List Gate.Event}
    (path : Reached i before ⟨.analyzing n warned, emitted⟩ events)
    (positive : 0 < i.jobs) (maximum : i.durationMax = durationMax)
    (units : i.ticksPerSecond = ticksPerSecond) (r : Projection)
    (contract : Creusot.Satisfies { i with remaining := n } r) :
    before = [.reset] ∧ warned = r.shortfall ∧
      events = if r.shortfall then [.observe n, .ack] else [.observe n] :=
  ⟨path.project.1, Gate.analysis_order path.project.2 positive maximum units r contract⟩

end HoiminOracle.TopBudgetProjection.Gate.Overlap
