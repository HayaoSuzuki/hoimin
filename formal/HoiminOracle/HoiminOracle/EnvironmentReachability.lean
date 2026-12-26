import HoiminOracle.EnvironmentProgress
import HoiminOracle.EnvironmentRetry

namespace HoiminOracle.EnvironmentDisposal.Retry

open Batch EnvironmentHandoff EnvironmentHandoff.Progress

variable {n : Nat} {s t : Model n} {es : List (Event n)}

-- A missing certificate matters only if another grant is needed.
def CanFinish (s : Model n) : Prop := intact s ∨ pending s.pool = false

instance (s : Model n) : Decidable (CanFinish s) := by unfold CanFinish; infer_instance

-- Errors that already have a final disposition survive every future
-- snapshot. Deferred and awaiting commands can still succeed.
def retained : Option Issue → Option Issue
  | some .deferred | some .awaitingReceipt => none
  | issue => issue

theorem necessary (h : run s es = some t) (done : Settled t.pool) : CanFinish s := by
  cases good : intact s with
  | true => exact Or.inl good
  | false =>
    refine Or.inr ?_
    have clear := done.1
    simp [pending, List.mem_finRange] at clear ⊢
    intro i owed
    exact clear i (deferred_forever good h i owed).1

theorem unavoidable (h : run s es = some t) (i : Fin n)
    (fixed : retained (snapshot s.pool i) ≠ none) :
    snapshot t.pool i = retained (snapshot s.pool i) := by
  have submitted : snapshot s.pool i ≠ some .deferred := by
    intro eq
    simp [eq, retained] at fixed
  have published : snapshot s.pool i ≠ some .awaitingReceipt := by
    intro eq
    simp [eq, retained] at fixed
  rw [published_persists (refines h) i submitted published]
  unfold retained
  split <;> simp_all

private def success (_ : Fin n) : Outcome := ⟨.exit 0, true⟩

private theorem permitted {r : Registry n} {c : Command n} (ok : CanFinish s)
    (h : next s.pool c = some r) (good : cooperative success c) :
    advance s (.batch c) = some { s with pool := r } ∧
    CanFinish { s with pool := r } := by
  rcases ok with proof | no
  · exact ⟨by simp [advance, proof, h], Or.inl proof⟩
  have notSubmit : c ≠ .submit true := by
    intro eq
    subst c
    have can := (Batch.submit_iff (s := s.pool) true).mp (by simp [h])
    simp [no] at can
  refine ⟨by simp [advance, notSubmit, h], Or.inr ?_⟩
  change pending r = false
  simp [pending, List.mem_finRange] at no ⊢
  intro i
  rw [return_iff_cutoff h i (no i)]
  intro eq
  simp [eq, cooperative] at good

private theorem preserve {p q : Registry n} {c : Command n}
    (h : next p c = some q) (good : cooperative success c) (i : Fin n) :
    retained (snapshot q i) = retained (snapshot p i) := by
  have atSlot : q.slots i = step (p.slots i) (Batch.project i c) :=
    projection (cs := [c]) (by simp [execute, h]) i
  unfold snapshot
  rw [atSlot]
  cases c <;> simp [cooperative] at good <;> subst_vars <;>
    simp [Batch.project] <;> (try split) <;> cases p.slots i <;>
    simp [step, observe, retained, success]
  case submit.owed funded => cases funded <;> rfl

private theorem lift {q : Registry n} {cs : List (Command n)} (ok : CanFinish s)
    (h : execute s.pool cs = some q) (good : ∀ c ∈ cs, cooperative success c) :
    run s (cs.map Event.batch) = some { s with pool := q } ∧
    ∀ i, retained (snapshot q i) = retained (snapshot s.pool i) := by
  induction cs generalizing s with
  | nil =>
    simp [execute] at h
    subst q
    exact ⟨rfl, fun _ => rfl⟩
  | cons c cs ih =>
    obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp h
    simp only [List.forall_mem_cons] at good
    obtain ⟨one, remains⟩ := permitted ok first good.1
    obtain ⟨later, result⟩ := ih remains rest good.2
    exact ⟨by simp [run, one, later], fun i => (result i).trans (preserve first good.1 i)⟩

-- A single continuation realizes all the per-ID minima simultaneously.
-- The environment must supply funding, successful launches and complete
-- results. Existing failures are never cleared.
theorem best_case (proof : quiet s.pool) (ok : CanFinish s) :
    ∃ es t, run s es = some t ∧ Settled t.pool ∧ es.length ≤ 3 * remaining s.pool ∧
      ∀ i, snapshot t.pool i = retained (snapshot s.pool i) := by
  obtain ⟨cs, q, h, done, bound, good⟩ := settle proof success
  obtain ⟨accepted, kept⟩ := lift ok h good
  refine ⟨_, _, accepted, done, by simpa using bound, fun i => ?_⟩
  change snapshot q i = _
  rw [← kept i]
  simp [Settled, busy, pending, List.mem_finRange] at done
  have idle := done.2 i
  have spent := done.1 i
  cases e : q.slots i <;> simp [e, snapshot, observe, retained] at idle spent ⊢
  rename_i o
  rcases o with ⟨termination, complete⟩
  cases complete <;> cases termination <;> simp <;> split <;> rfl

theorem finish_iff (proof : quiet s.pool) :
    (∃ es t, run s es = some t ∧ Settled t.pool) ↔ CanFinish s := by
  constructor
  · rintro ⟨_, _, accepted, done⟩
    exact necessary accepted done
  · intro ok
    obtain ⟨es, t, accepted, done, _⟩ := best_case proof ok
    exact ⟨es, t, accepted, done⟩

theorem clear_iff (proof : quiet s.pool) :
    (∃ es t, run s es = some t ∧ Settled t.pool ∧ ∀ i, snapshot t.pool i = none) ↔
      CanFinish s ∧ ∀ i, retained (snapshot s.pool i) = none := by
  constructor
  · rintro ⟨_, _, accepted, done, clear⟩
    refine ⟨necessary accepted done, fun i => ?_⟩
    by_cases fixed : retained (snapshot s.pool i) = none
    · exact fixed
    · exact (unavoidable accepted i fixed).symm.trans (clear i)
  · rintro ⟨ok, noneLeft⟩
    obtain ⟨es, t, accepted, done, _, kept⟩ := best_case proof ok
    exact ⟨es, t, accepted, done, fun i => (kept i).trans (noneLeft i)⟩

end HoiminOracle.EnvironmentDisposal.Retry
