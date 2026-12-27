import HoiminOracle.ManagedEnvironmentClaims

namespace HoiminOracle.ManagedEnvironment.Sparse

open Contention Contention.Interruption
open EnvironmentHandoff (ids)

variable {k n now deadline w : Nat} {a : Fin k → Nat} {i : Fin k}
  {cs : List (Command k)} {xs : List (Input k)} {m : Model k}
  {r : Drain.Reads} {p : Pool.State}

-- Enumerate tickets, not the interval up to the largest worker number.
-- Keep only first allocations. Sorting them also permutes their payloads.
def sources (a : Fin k → Nat) (cs : List (Command k)) : List (Fin k) :=
  ((List.finRange k).filter fun i => issuer a (a i) cs == some i).mergeSort
    (fun i j => decide (a i ≤ a j))

def keys (a : Fin k → Nat) (cs : List (Command k)) := (sources a cs).map a

theorem selected : i ∈ sources a cs ↔ issuer a (a i) cs = some i := by
  simp [sources, List.mem_finRange]

theorem contains : w ∈ keys a cs ↔ ∃ i, issuer a w cs = some i ∧ a i = w := by
  simp only [keys, List.mem_map, selected]
  constructor <;> rintro ⟨j, h, rfl⟩ <;> exact ⟨j, h, rfl⟩

theorem bound (a : Fin k → Nat) (cs : List (Command k)) : (keys a cs).length ≤ k := by
  simp only [keys, List.length_map, sources, List.length_mergeSort]
  exact Nat.le_trans (List.length_filter_le ..) (by simp)

theorem ordered (a : Fin k → Nat) (cs : List (Command k)) :
    (keys a cs).Pairwise (· < ·) := by
  have fresh : (List.finRange k).Nodup := by
    rw [List.Nodup, List.pairwise_iff_getElem]
    intro i j _ _ lt
    simp
    omega
  have sorted : (sources a cs).Pairwise (fun i j => a i ≤ a j) := by
    unfold sources
    have h := List.pairwise_mergeSort (le := fun i j => decide (a i ≤ a j))
      (by simp; omega) (by simp; omega)
      ((List.finRange k).filter fun i => issuer a (a i) cs == some i)
    simpa using h
  have unique : (sources a cs).Nodup :=
    (List.mergeSort_perm _ _).symm.nodup (List.Pairwise.filter _ fresh)
  rw [keys, List.pairwise_map]
  apply (sorted.and unique).imp_of_mem
  intro i j first second h
  apply Nat.lt_of_le_of_ne h.1
  intro same
  have eq := selected.mp first
  rw [same, selected.mp second] at eq
  exact h.2 (Option.some.inj eq.symm)

private theorem ascending {left right : List Nat} (l : left.Pairwise (· < ·))
    (r : right.Pairwise (· < ·)) (eq : ∀ w, w ∈ left ↔ w ∈ right) : left = right := by
  apply List.Perm.eq_of_pairwise (fun _ _ _ _ x y => False.elim (Nat.lt_asymm x y)) l r
  apply List.perm_iff_count.mpr
  intro w
  have a : left.Nodup := l.imp Nat.ne_of_lt
  have b : right.Nodup := r.imp Nat.ne_of_lt
  rw [a.count, b.count]
  simp [eq w]

theorem clipped (path : execute a {} xs = some m)
    (ok : Drain.authorize n (snapshot n (view m)) r now deadline = some p) :
    ids n p = (keys a (xs.flatMap encode)).filter (· < n) := by
  apply ascending (List.pairwise_lt_range.filter _) ((ordered _ _).filter _)
  intro w
  by_cases hw : w < n
  · simpa [ids, hw, contains] using destroy_source path ok hw
  · simp [hw]

theorem exact_iff (path : execute a {} xs = some m)
    (ok : Drain.authorize n (snapshot n (view m)) r now deadline = some p) :
    ids n p = keys a (xs.flatMap encode) ↔
      ∀ i, issuer a (a i) (xs.flatMap encode) = some i → a i < n := by
  rw [clipped path ok, List.filter_eq_self]
  simp [keys, selected]

def ticket (a : Fin k → Nat) (cs : List (Command k)) (j : Fin (keys a cs).length) : Fin k :=
  (sources a cs).get ⟨j.val, by simpa [keys] using j.isLt⟩

theorem ticket_at (j : Fin (keys a cs).length) :
    a (ticket a cs j) = (keys a cs).get j ∧
      issuer a ((keys a cs).get j) cs = some (ticket a cs j) := by
  have eq : a (ticket a cs j) = (keys a cs).get j :=
    (List.getElem_map a (l := sources a cs) (i := j.val) (h := j.isLt)).symm
  refine ⟨eq, ?_⟩
  rw [← eq, ← selected]
  exact List.get_mem ..

theorem strict (x y : Fin (keys a cs).length) (before : x < y) :
    a (ticket a cs x) < a (ticket a cs y) := by
  rw [(ticket_at x).1, (ticket_at y).1]
  exact List.pairwise_iff_getElem.mp (ordered a cs) x.val y.val x.isLt y.isLt before

-- With a sufficient bound, work depends on the actual allocations,
-- not on the cardinality of the worker interval.
theorem submits {extra : List DispatchRegistration.Ticket}
    (path : execute a {} xs = some m) (closed : (view m).sealed)
    (first : r.lifecycle.tickets = (frame (view m)).tickets ++ extra) (ordered : Drain.Ordered r)
    (cover : ∀ j, issuer a (a j) (xs.flatMap encode) = some j → a j < n) :
    Drain.submits n (snapshot n (view m)) r now deadline ↔
      now < deadline ∧ active (view m) = 0 ∧
      (∀ t ∈ extra, t.slot.cost.report = (true, true)) ∧ keys a (xs.flatMap encode) ≠ [] := by
  unfold Drain.submits
  cases ok : Drain.authorize n (snapshot n (view m)) r now deadline with
  | none =>
    have never := authorization (n := n) (now := now) (deadline := deadline)
      (from_empty path).1 closed first ordered
    simp [ok] at never
    simp
    grind
  | some q =>
    obtain ⟨funded, idle, clear⟩ := (authorization (n := n) (now := now) (deadline := deadline)
      (from_empty path).1 closed first ordered).mp (by simp [ok])
    simp only [EnvironmentHandoff.funded_iff, (exact_iff path ok).mpr cover, funded,
      idle, true_and]
    exact ⟨fun h => ⟨clear, h⟩, And.right⟩

-- Counting tickets as the upper bound would omit this interrupted
-- worker. Both observations have exactly the same evidence and budget.
private def one (_ : Fin 1) := 1
private def calls : List (Input 1) := [.normal (.act 0 .submit), .normal (.act 0 .poll),
  .normal (.act 0 .claim), .interrupt 0, .normal .close]
private def lost := (execute one {} calls).getD {}
private def reads : Drain.Reads :=
  let f := frame (view lost)
  ⟨f, f, f, f, f⟩

theorem undersized :
    execute one {} calls = some lost ∧ keys one (calls.flatMap encode) = [1] ∧
    (Drain.authorize 1 (snapshot 1 (view lost)) reads 0 1).isSome ∧
    Drain.submits 1 (snapshot 1 (view lost)) reads 0 1 = false ∧
    Drain.submits 2 (snapshot 2 (view lost)) reads 0 1 = true := by
  refine ⟨rfl, ?_, rfl, rfl, rfl⟩
  have win : issuer one (one 0) (calls.flatMap encode) = some 0 := rfl
  simp [keys, sources, List.finRange_succ, win]
  rfl

end HoiminOracle.ManagedEnvironment.Sparse
