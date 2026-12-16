import HoiminOracle.EffectQueue

namespace HoiminOracle.EffectQueue

open Completion (Command Ledger Journal Represents)
open EffectRouting (Offer History insertId outstanding)
open CancellationPool (Action)

variable {s t : Ledger} {q r : List Item} {cs : List Command} {os : List Offer}

-- The dequeued prefix plus the remaining suffix can lose IDs during
-- pruning. Requeuing cannot duplicate an ID or change the order.
theorem Trace.fifo (h : Trace s q cs os t r) :
    s.next ≤ t.next ∧
    (os.map Offer.id ++ r.map Item.id).Sublist
      (q.map Item.id ++ List.range' s.next (t.next - s.next)) := by
  induction h with
  | nil => simp
  | @issue s q cs os t r kind w room _ ih =>
    have lt : s.next + 1 ≤ t.next := ih.1
    refine ⟨by omega, ?_⟩
    rw [show t.next - s.next = t.next - (s.next + 1) + 1 by omega, List.range'_succ]
    simpa [List.map_append, List.append_assoc, Ledger.issue] using ih.2
  | complete _ _ ih | retire _ ih | retry _ ih => exact ih
  | @sweep s q cs os t r _ ih =>
    have kept : (q.filter (live s)).Sublist q := List.filter_sublist
    exact ⟨ih.1, ih.2.trans ((kept.map Item.id).append_right _)⟩
  | @take s x q cs os t r p _ ih =>
    exact ⟨ih.1, ih.2.cons_cons x.id⟩

private theorem candidates (os : List Offer) :
    (os.filterMap Offer.target).Sublist (os.map Offer.id) := by
  induction os with
  | nil => exact .refl _
  | cons o os ih =>
    cases h : o.eligible
    · simpa [List.filterMap_cons, Offer.target, h] using ih.cons o.id
    · simpa [List.filterMap_cons, Offer.target, h] using ih.cons_cons o.id

variable {gs : List Action} {shell : ShellDrain.State}

-- This also covers a prefix ending between grant and submission.
theorem submission_fifo (h : Trace Ledger.start [] cs os t r)
    (routing : History {} os gs shell) :
    (gs.filterMap insertId ++ outstanding shell ++ r.map Item.id).Pairwise (· < ·) := by
  have subset := (EffectRouting.submission_order routing).trans (candidates os)
  have all := (subset.append_right (r.map Item.id)).trans h.fifo.2
  exact (List.pairwise_lt_range' 1).sublist all

theorem pending_at_offer (h : Trace Ledger.start [] cs os t r)
    (routing : History {} os gs shell) {id : Nat} (used : Action.insert id ∈ gs) :
    ∃ pre post w, cs = pre ++ post ∧
      (Completion.run Journal.step .start pre).1.slot id = .pending w := by
  obtain ⟨o, mem, rfl, pending, _⟩ := EffectRouting.insertion_origin routing used
  obtain ⟨pre, post, split, eq⟩ := h.recorded Represents.start o mem
  refine ⟨pre, post, ?_⟩
  rw [pending] at eq
  cases slot : (Completion.run Journal.step Journal.start pre).1.slot o.id <;>
    simp [slot, split, Completion.Slot.work] at eq ⊢

-- No old offers after a retirement can reach the gate. The initial
-- owner condition matters: a previously granted request could otherwise
-- be inserted without a fresh offer.
theorem retirement_barrier (h : Trace s.retire q cs os t r)
    {start : ShellDrain.State} (free : start.pc = .scheduling)
    (routing : History start os gs shell) :
    ∀ i, Action.dispatch i ∈ gs ∨ Action.insert i ∈ gs → s.next ≤ i := by
  intro i mem
  apply Nat.le_of_not_lt
  intro old
  apply (h.absent old rfl).1
  rcases mem with sent | used
  · exact routing.projected.2.subset (List.mem_filterMap.mpr ⟨_, sent, rfl⟩)
  · apply (EffectRouting.submission_order_from_free routing free).subset
    exact List.mem_append.mpr (.inl (List.mem_filterMap.mpr ⟨_, used, rfl⟩))

end HoiminOracle.EffectQueue
