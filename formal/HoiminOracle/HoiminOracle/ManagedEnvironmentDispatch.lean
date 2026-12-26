import HoiminOracle.ManagedEnvironmentSampling

namespace HoiminOracle.ManagedEnvironment.Contention.Dispatch

open Interruption (Input Model execute encode Slice)
open CancellationPool (Action)
open DispatchRegistration (inserts Stopped)

-- The gate uses process effect IDs. Contention uses ticket positions.
-- Repeated worker IDs therefore do not collapse distinct registrations.
def name (effect : Nat → Nat) : Action → Action
  | .insert i => .insert (effect i)
  | other => other

def Aligned {k : Nat} (effect : Nat → Nat) (gs : List Action) (xs : List (Input k)) :=
  gs.filter inserts = ((xs.flatMap encode).flatMap insert).map (name effect)

variable {k n now deadline : Nat} {a : Fin k → Nat} {effect : Nat → Nat}
  {p b c d e : Model k} {xs ys ab bc cd de : List (Input k)}
  {s t : CancellationPool.State} {past gs : List Action}

-- Matching the two cumulative logs at both boundaries suffices. Do
-- not assume that a delayed future has already been polled or dropped.
theorem suffix (before : Aligned effect past xs)
    (after : Aligned effect (past ++ gs) (xs ++ ys)) : Aligned effect gs ys := by
  unfold Aligned at before after ⊢
  rw [List.filter_append, before, List.flatMap_append, List.flatMap_append,
    List.map_append] at after
  exact List.append_cancel_left after

theorem stopped (matchIds : Aligned effect gs ys)
    (stop : Stopped s gs) (path : CancellationPool.run s gs = some t) :
    (ys.flatMap encode).flatMap insert = [] := by
  have no := (DispatchRegistration.no_insert stop path).1
  have empty : gs.filter inserts = [] := by
    simp [List.filter_eq_nil_iff, List.any_eq_false] at no ⊢
    exact no
  exact List.map_eq_nil_iff.mp (matchIds.symm.trans empty)

theorem after_publication (matchIds : Aligned effect gs ys)
    (before : CancellationPool.run {} past = some s) (published : s.published)
    (path : CancellationPool.run s gs = some t) (later : execute a p ys = some b) :
    Slice a p b := by
  have stop : Stopped s gs :=
    ⟨DispatchRegistration.published_free before published, Or.inl published⟩
  exact ⟨ys, later, stopped matchIds stop path⟩

-- One gate history covers all four gaps. No lockstep correspondence
-- between gate actions and counter loads is required.
theorem observed (before : Aligned effect past xs)
    (after : Aligned effect (past ++ gs) (xs ++ (ab ++ bc ++ cd ++ de)))
    (stop : Stopped s gs) (gate : CancellationPool.run s gs = some t)
    (start : execute a {} xs = some p) (closed : p.raw.sealed)
    (one : execute a p ab = some b) (two : execute a b bc = some c)
    (three : execute a c cd = some d) (four : execute a d de = some e) :
    let reads : Drain.Reads :=
      ⟨frame p.raw, frame b.raw, frame c.raw, frame d.raw, frame e.raw⟩
    Drain.submits n (snapshot n (Interruption.view e)) reads now deadline ↔
      now < deadline ∧ active p.raw = 0 ∧ ∃ w, w < n ∧ p.raw.slots w ≠ .unused := by
  have none := stopped (suffix before after) stop gate
  simp only [List.flatMap_append, List.append_eq_nil_iff] at none
  obtain ⟨⟨⟨h₁, h₂⟩, h₃⟩, h₄⟩ := none
  exact Interruption.sampled start closed ⟨_, one, h₁⟩ ⟨_, two, h₂⟩
    ⟨_, three, h₃⟩ ⟨_, four, h₄⟩

-- An outstanding dispatch lock can still turn into a registration
-- after a cancellation timestamp, even without a new dispatch action.
theorem recorded_is_insufficient :
    let prefixGate : List Action := [.dispatch 81, .insert 81, .dispatch 92, .record 3 7]
    let tailGate : List Action := [.insert 92, .publish 3]
    let effect := fun i => if i = 0 then 81 else 92
    let first := [Input.normal (Command.act (0 : Fin 2) .submit)]
    let next := [Input.normal (Command.act (1 : Fin 2) .submit)]
    ∃ s t, CancellationPool.run {} prefixGate = some s ∧
      s.first = some 7 ∧ s.owner = some 92 ∧ s.published = false ∧
      tailGate.any DispatchRegistration.dispatches = false ∧
      CancellationPool.run s tailGate = some t ∧ t.published ∧
      Aligned effect prefixGate first ∧
      Aligned effect (prefixGate ++ tailGate) (first ++ next) ∧
      ¬ Aligned effect (prefixGate ++ tailGate) (next ++ first) ∧
      ¬ Stopped s tailGate := by
  exact ⟨_, _, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, nofun,
    fun h => nomatch (show some 92 = none from h.1)⟩

end HoiminOracle.ManagedEnvironment.Contention.Dispatch
