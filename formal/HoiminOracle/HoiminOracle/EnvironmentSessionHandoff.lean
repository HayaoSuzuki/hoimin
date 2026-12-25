import HoiminOracle.EnvironmentPoolSettlement
import HoiminOracle.ManagedEnvironmentSession

namespace HoiminOracle.EnvironmentHandoff.Scheduled

open ManagedEnvironment ManagedEnvironment.Pool EnvironmentDisposal
open Global

variable {n : Nat} {x y : Session.Model} {c : Pool.Command} {cs : List Pool.Command}

-- The scheduling guard includes cleanup. Without a successful baseline,
-- no nonzero worker could have acquired a handle in the first place.
def BaselineInvariant (x : Session.Model) : Prop :=
  x.passed = false → x.kills = 0 ∧ ∀ w, w ≠ 0 → x.pool.slots w = .unused

private theorem keep (old : BaselineInvariant x) (h : Session.next n x c = some y) : BaselineInvariant y := by
  obtain ⟨allowed, pool, passed, kills⟩ := Session.transition h
  intro no
  have base : x.passed = false := by simp [passed] at no; exact no.1
  obtain ⟨zero, unused⟩ := old base
  refine ⟨by simp [kills, zero, Session.score, base], fun w diff => ?_⟩
  have history := Pool.projection pool w
  have empty : Pool.project w (Session.expand x c) = [] := by
    cases c with
    | worker i e =>
      simp [Session.allowed, base] at allowed
      subst i
      unfold Session.expand
      split <;> simp [Pool.project, diff]
    | stop | drain =>
      unfold Session.expand
      split <;> simp [Pool.project]
  rw [empty, unused w diff] at history
  generalize y.pool.slots w = slot at history ⊢
  cases history
  rfl

theorem baseline_invariant (h : Session.run n {} cs = some y) : BaselineInvariant y := by
  suffices aux : ∀ x, BaselineInvariant x → Session.run n x cs = some y → BaselineInvariant y from
    aux {} (fun _ => ⟨rfl, fun _ _ => rfl⟩) h
  clear h
  induction cs with
  | nil => intro x prior eq; simp [Session.run] at eq; exact eq ▸ prior
  | cons c cs ih =>
    intro x prior eq
    obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp eq
    exact ih u (keep prior first) rest

-- This is the converse of Session.closed_results on reachable states.
-- A pool suffix cannot bypass baseline admission after closure.
theorem lift_closed (old : BaselineInvariant x) (closed : x.pool.gate ≠ .accepting)
    {q : Pool.State} (h : Pool.run n x.pool cs = some q) :
    Session.run n x cs = some { x with pool := q } := by
  induction cs generalizing x with
  | nil =>
    simp [Pool.run] at h
    simp [Session.run, ← h]
  | cons c cs ih =>
    obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp h
    have allowed : Session.allowed x c := by
      cases c with
      | stop | drain => rfl
      | worker i e =>
        by_cases pass : x.passed
        · simp [Session.allowed, pass]
        have no : x.passed = false := by simpa using pass
        by_cases zero : i = 0
        · simp [Session.allowed, zero]
        have unused := (old no).2 i zero
        cases gate : x.pool.gate <;> simp [Pool.next, unused, gate, ManagedEnvironment.step] at first closed
    have one : Pool.run n x.pool [c] = some u := by simp [Pool.run, first]
    have next : Session.next n x c = some { x with pool := u } := by
      simp [Session.next, allowed, Session.expand, Session.baselineFailure, closed, one, Session.score]
    have later := ih (keep old next) (Pool.stays_closed closed one) rest
    simp [Session.run, next, later]

theorem shutdown (h : Session.run n {} cs = some x)
    {p : Pool.State} {reaped joined : Bool}
    (drain : Pool.next n x.pool (.drain reaped joined) = some p)
    {es : List (Retry.Event (ids n p).length)} {last}
    (attempts : Retry.run { pool := start _ } es = some last) :
    ∃ q, Session.run n x (.drain reaped joined :: translate (ids n p) (Retry.commands es)) =
        some { x with pool := q } ∧ Aligned n p last.pool q ∧
      (Complete n q ↔ Settled last.pool) ∧
      (Clean n q ↔ ∀ i, Batch.snapshot last.pool i = none) := by
  obtain ⟨_, history⟩ := Session.refines h
  have initial := first_drain history drain
  have closed : x.pool.gate ≠ .accepting := by simp [Pool.next] at drain; simp [drain.1.1]
  obtain ⟨q, tail, a⟩ := refinement_all initial.1 (Retry.refines attempts)
  exact ⟨q, lift_closed (baseline_invariant h) closed (by simp [Pool.run, drain, tail]), a,
    complete_iff initial a, Global.clean_iff initial a⟩

end HoiminOracle.EnvironmentHandoff.Scheduled
