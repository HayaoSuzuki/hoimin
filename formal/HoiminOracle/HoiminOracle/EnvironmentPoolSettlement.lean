import HoiminOracle.EnvironmentPoolReplay

namespace HoiminOracle.EnvironmentHandoff.Global

open ManagedEnvironment EnvironmentDisposal

variable {n : Nat} {p q r : Pool.State} {history : List Pool.Command}
  {s : Batch.Registry (ids n p).length}

-- Taking the list again after a launch would hide destroying workers.
-- Establish the required snapshot from the first accepted drain.
def Initial (n : Nat) (p : Pool.State) : Prop :=
  p.gate = .drained ∧ ∀ w, w < n → w ∉ ids n p → p.slots w = .unused

private theorem earlier {c : Pool.Command}
    (h : Pool.next n p c = some q) (before : q.gate ≠ .drained) :
    p.gate ≠ .drained ∧ ∀ w, destroyed (q.slots w) = destroyed (p.slots w) := by
  cases c with
  | stop =>
    simp [Pool.next] at h
    obtain ⟨gate, rfl⟩ := h
    simp [gate]
  | drain =>
    simp [Pool.next] at h
    obtain ⟨_, rfl⟩ := h
    contradiction
  | worker i e =>
    simp [Pool.next] at h
    obtain ⟨_, d, change, rfl⟩ := h
    have closed : p.gate ≠ .drained := by
      intro eq
      simp [Pool.update, eq, closeGate] at before
    refine ⟨closed, fun w => ?_⟩
    by_cases same : w = i
    · subst w
      simp only [Pool.update, ite_true]
      unfold ManagedEnvironment.step at change
      split at change <;> simp_all [destroyed] <;> grind
    · simp [Pool.update, same]

private theorem pristine (h : Pool.run n p history = some q) (before : q.gate ≠ .drained)
    (w : Nat) : p.gate ≠ .drained ∧ destroyed (q.slots w) = destroyed (p.slots w) := by
  induction history generalizing p with
  | nil => simp [Pool.run] at h; simp [h, before]
  | cons c cs ih =>
    obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp h
    obtain ⟨prior, eq⟩ := ih rest
    obtain ⟨gate, same⟩ := earlier first prior
    exact ⟨gate, eq.trans (same w)⟩

theorem first_drain (h : Pool.run n {} history = some r) {reaped joined : Bool}
    (drain : Pool.next n r (.drain reaped joined) = some p) : Initial n p := by
  have valid := Pool.preserves (Pool.reachable h) drain
  simp [Pool.next] at drain
  obtain ⟨⟨closed, _⟩, rfl⟩ := drain
  refine ⟨rfl, fun w hw missing => ?_⟩
  have fresh : destroyed (r.slots w) = 0 := (pristine h (by simp [closed]) w).2
  have idle := (Pool.zero_iff_quiet valid).mp (valid.2 rfl) w hw
  cases e : r.slots w <;>
    simp [ids, Pool.next, ManagedEnvironment.step, hw, e, Pool.busy, destroyed] at fresh idle missing ⊢

def Complete (n : Nat) (q : Pool.State) : Prop :=
  ∀ w, w < n → q.slots w = .unused ∨ q.slots w = .done ∨ q.slots w = .leaked

def Clean (n : Nat) (q : Pool.State) : Prop :=
  ∀ w, w < n → q.slots w = .unused ∨ q.slots w = .done

private theorem all_iff (initial : Initial n p) (a : Aligned n p s q) (ok : Slot → Prop)
    (unused : ok .unused) :
    (∀ w, w < n → ok (q.slots w)) ↔
      ∀ i, ok (view (p.slots ((ids n p).get i)) (s.slots i)) := by
  constructor
  · intro every i
    rw [← a.selected i]
    exact every _ (List.mem_range.mp (List.mem_filter.mp ((ids n p).get_mem i)).1)
  · intro every w hw
    by_cases selected : w ∈ ids n p
    · obtain ⟨i, rfl⟩ := List.mem_iff_get.mp selected
      rw [a.selected]
      exact every i
    · rw [a.other w selected, initial.2 w hw selected]
      exact unused

theorem complete_iff (initial : Initial n p) (a : Aligned n p s q) :
    Complete n q ↔ Settled s := by
  unfold Complete
  rw [all_iff initial a (fun x => x = .unused ∨ x = .done ∨ x = .leaked) (Or.inl rfl)]
  simp [-List.get_eq_getElem, Settled, Batch.busy, Batch.pending, List.mem_finRange, ← forall_and]
  apply forall_congr'
  intro i
  rcases (eligible i).2 with old | old <;> cases e : s.slots i <;>
    simp [-List.get_eq_getElem, view, old] <;> grind

theorem clean_iff (initial : Initial n p) (a : Aligned n p s q) :
    Clean n q ↔ ∀ i, Batch.snapshot s i = none := by
  unfold Clean
  rw [all_iff initial a (fun x => x = .unused ∨ x = .done) (Or.inl rfl)]
  apply forall_congr'
  intro i
  rcases (eligible i).2 with old | old <;> cases e : s.slots i <;>
    simp [-List.get_eq_getElem, view, old, Batch.snapshot] <;> grind [observe]

-- Include the original history, the certificate and the whole retry
-- history. Loss markers can block further grants without erasing IDs.
theorem lifecycle (h : Pool.run n {} history = some r) {reaped joined : Bool}
    (drain : Pool.next n r (.drain reaped joined) = some p)
    {es : List (Retry.Event (ids n p).length)} {last}
    (attempts : Retry.run { pool := start _ } es = some last) :
    ∃ q, Pool.run n {} (history ++ .drain reaped joined ::
          translate (ids n p) (Retry.commands es)) = some q ∧
      Aligned n p last.pool q ∧ q.active = 0 ∧
      (Complete n q ↔ Settled last.pool) ∧
      (Clean n q ↔ ∀ i, Batch.snapshot last.pool i = none) := by
  have initial := first_drain h drain
  obtain ⟨q, tail, a⟩ := refinement_all initial.1 (Retry.refines attempts)
  have valid := Pool.run_valid (Pool.preserves (Pool.reachable h) drain) tail
  refine ⟨q, ?_, a, valid.2 a.drained, complete_iff initial a, clean_iff initial a⟩
  exact Pool.append_run h (by simp [Pool.run, drain, tail])

end HoiminOracle.EnvironmentHandoff.Global
