import HoiminOracle.ManagedEnvironmentRegistration

namespace HoiminOracle.ManagedEnvironment.Contention

open DispatchRegistration (Ticket)
open EnvironmentHandoff (ids)

variable {k n : Nat} {a : Fin k → Nat} {p : State k} {cs : List (Command k)}
  {q : Pool.State} {r : Drain.Reads} {extra : List Ticket} {now deadline : Nat}

-- This is a snapshot for the first drain. The registry may close while
-- an existing owner is preparing its test. It is not a scheduler stop.
def snapshot (n : Nat) (p : State k) : Pool.State :=
  { gate := if p.sealed then .closed else .accepting
    slots := p.slots
    active := Pool.count n p.slots }

theorem counted (n : Nat) (p : State k) : Pool.Valid n (snapshot n p) := by
  refine ⟨rfl, ?_⟩
  cases h : p.sealed <;> simp [snapshot, h]

-- Other tickets can account for work outside the registry, including
-- outstanding supervisor destruction or a sticky evidence failure.
theorem tracked (path : run a {} cs = some p)
    (first : r.lifecycle.tickets = (frame p).tickets ++ extra) :
    Drain.Tracked n (snapshot n p) r.lifecycle := by
  have len : r.lifecycle.tickets.length = k + extra.length := by
    simp [first, frame, Drain.frame]
  refine ⟨fun i => if h : i.val < k then some (a ⟨i.val, h⟩) else none, ?_⟩
  intro w _ busy
  change Pool.busy (p.slots w) at busy
  rcases reachable path w with stable | ⟨_, i, unique⟩
  · rcases stable.1 with h | h | h <;> simp [h, Pool.busy] at busy
  obtain ⟨target, held⟩ := (unique i).mpr rfl
  refine ⟨⟨i.val, by omega⟩, by simp [target], ?_⟩
  simp [List.get_eq_getElem, first, frame, Drain.frame, Job.ticket, held, Drain.Held]

theorem authorization (path : run a {} cs = some p) (closed : p.sealed)
    (first : r.lifecycle.tickets = (frame p).tickets ++ extra) (ordered : Drain.Ordered r) :
    (Drain.authorize n (snapshot n p) r now deadline).isSome ↔
      now < deadline ∧ active p = 0 ∧ ∀ t ∈ extra, t.slot.cost.report = (true, true) := by
  rw [Drain.authorize_valid_iff (counted n p) (by simp [snapshot, closed])
    (tracked path first) ordered, ← clear_iff]
  simp [Drain.Clear, first, forall_and, or_imp]

-- The list contains exactly the workers with an obligation. No
-- successful preparation is required for a partial create to appear.
theorem table (path : run a {} cs = some p)
    (ok : Drain.authorize n (snapshot n p) r now deadline = some q)
    (w : Nat) (hw : w < n) : w ∈ ids n q ↔ p.slots w ≠ .unused := by
  unfold Drain.authorize at ok
  split at ok <;> try contradiction
  have settled := (Pool.drain_valid_iff (counted n p) _ _).mp
    (Option.isSome_iff_exists.mpr ⟨q, ok⟩)
  have quiet : Pool.busy (p.slots w) = false := settled.2.1 w hw
  simp [Pool.next] at ok
  obtain ⟨_, rfl⟩ := ok
  rcases reachable path w with stable | busy
  · rcases stable.1 with h | h | h <;> simp [ids, hw, Pool.next, snapshot, h, step]
  · rcases busy.1 with h | h <;> simp [Pool.busy, h] at quiet

theorem submits_iff (path : run a {} cs = some p) (closed : p.sealed)
    (first : r.lifecycle.tickets = (frame p).tickets ++ extra) (ordered : Drain.Ordered r) :
    Drain.submits n (snapshot n p) r now deadline ↔
      now < deadline ∧ active p = 0 ∧
      (∀ t ∈ extra, t.slot.cost.report = (true, true)) ∧
      ∃ w, w < n ∧ p.slots w ≠ .unused := by
  have auth := Drain.authorize_valid_iff (now := now) (deadline := deadline) (counted n p)
    (by simp [snapshot, closed]) (tracked path first) ordered
  rw [Drain.submits_of_table auth (fun ok => table path ok), ← clear_iff]
  simp [Drain.Clear, first, forall_and, or_imp, and_assoc, snapshot]

end HoiminOracle.ManagedEnvironment.Contention
