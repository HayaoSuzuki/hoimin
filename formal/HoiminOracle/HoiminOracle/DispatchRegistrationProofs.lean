import HoiminOracle.DispatchRegistration

namespace HoiminOracle.DispatchRegistration

open CancellationPool (State Action)
open DrainAccounting (Slot Event Progress total)

variable {s t : State} {a : Action} {gs past : List Action}
  {xs ys : List Ticket} {es : List Event}

-- Publication acquires the same mutex that covers registration and
-- insertion. Its timestamp alone does not imply an unlocked gate.
theorem published_free (before : CancellationPool.run {} past = some s)
    (published : s.published = true) : s.owner = none := by
  cases h : s.owner with
  | none => rfl
  | some id =>
    obtain ⟨lock, valid, _⟩ := CancellationPool.reachable before id
    exact False.elim (valid.2 published ((lock id).mpr h))

-- The scheduler can stop offering work even if nobody published an
-- external cancellation. In either case, no grant may be outstanding.
def Stopped (s : State) (gs : List Action) : Prop :=
  s.owner = none ∧ (s.published = true ∨ gs.any dispatches = false)

private theorem stopped_step (stop : Stopped s (a :: gs))
    (ok : CancellationPool.step s a = some t) :
    inserts a = false ∧ Stopped t gs := by
  obtain ⟨free, halted⟩ := stop
  cases a with
  | insert => simp [CancellationPool.step, free] at ok
  | dispatch id =>
    have published : s.published = true := by simpa [dispatches] using halted
    simp [CancellationPool.step, free, published] at ok
    obtain ⟨_, rfl⟩ := ok
    exact ⟨rfl, rfl, Or.inl rfl⟩
  | record | publish | spawn =>
    simp [CancellationPool.step, free] at ok
    obtain ⟨_, rfl⟩ := ok
    simp only [List.any_cons, dispatches, Bool.false_or] at halted
    exact ⟨rfl, rfl, by first | exact halted | exact Or.inl rfl⟩

theorem no_insert (stop : Stopped s gs)
    (ok : CancellationPool.run s gs = some t) :
    gs.any inserts = false ∧ t.owner = none := by
  induction gs generalizing s with
  | nil => obtain rfl := Option.some.inj ok; exact ⟨rfl, stop.1⟩
  | cons a rest ih =>
    obtain ⟨_, first, tail⟩ := Option.bind_eq_some_iff.mp ok
    obtain ⟨skip, closed⟩ := stopped_step stop first
    obtain ⟨none, free⟩ := ih closed tail
    exact ⟨by simp [skip, none], free⟩

theorem Trace.after_stop (h : Trace xs gs es ys) (stop : Stopped s gs)
    (ok : CancellationPool.run s gs = some t) :
    Progress (xs.map Ticket.slot) (ys.map Ticket.slot) := by
  refine ⟨es, h.walk, ?_⟩
  rw [h.registered, (no_insert stop ok).1]
  decide

theorem Trace.after_publication (h : Trace xs gs es ys)
    (before : CancellationPool.run {} past = some s) (published : s.published = true)
    (ok : CancellationPool.run s gs = some t) :
    Progress (xs.map Ticket.slot) (ys.map Ticket.slot) :=
  h.after_stop ⟨published_free before published, Or.inl published⟩ ok

-- A gap includes the actual gate state at each end. The caller can
-- continue polling, detaching and completing requests between loads.
structure Frame where
  gate : State
  tickets : List Ticket

def Frame.counts (f : Frame) := total (f.tickets.map Ticket.slot)

def Gap (x y : Frame) : Prop :=
  ∃ gs es, Trace x.tickets gs es y.tickets ∧ Stopped x.gate gs ∧
    CancellationPool.run x.gate gs = some y.gate

theorem Gap.progress {x y : Frame} (gap : Gap x y) :
    Progress (x.tickets.map Ticket.slot) (y.tickets.map Ticket.slot) := by
  obtain ⟨_, _, trace, stop, run⟩ := gap
  exact trace.after_stop stop run

theorem shutdown_poll {a b c d e : Frame}
    (ab : Gap a b) (bc : Gap b c) (cd : Gap c d) (de : Gap d e) :
    DrainAccounting.sample a.counts b.counts c.counts d.counts e.counts =
      ⟨a.counts.idle, a.counts.report⟩ :=
  DrainAccounting.ordered_loads ab.progress bc.progress cd.progress de.progress

-- A held dispatch grant is different from a completed insertion. Both
-- a queued cancellation request and an eventual insertion can be legal.
theorem pending_can_insert :
    ∃ s t, CancellationPool.run {} [.dispatch 0, .record 1 7] = some s ∧
      s.owner = some 0 ∧ s.first = some 7 ∧
      CancellationPool.run s [.insert 0, .publish 1] = some t ∧ t.published = true := by
  exact ⟨_, _, rfl, rfl, rfl, rfl, rfl⟩

theorem submitted_blocks_idle (left right : List Ticket) :
    (total ((left ++ Ticket.submitted :: right).map Ticket.slot)).idle = false := by
  simp only [List.map_append, List.map_cons, DrainAccounting.focus]
  simp [DrainAccounting.Counters.idle, DrainAccounting.merge, Ticket.slot,
    DrainAccounting.Slot.cost, Nat.add_eq_zero_iff]

end HoiminOracle.DispatchRegistration
