import HoiminOracle.SpoolWords

namespace HoiminOracle.SpoolCounter.Word

-- The production reader emits nonempty chunks of at most 8 KiB.
-- Construct such a partition symbolically, without expanding large runs.
def pipeSizes (total : Nat) : List UInt64 :=
  let tail := total % 8192
  List.replicate (total / 8192) 8192 ++
    if tail = 0 then [] else [UInt64.ofNat tail]

private theorem full_blocks (n : Nat) :
    (List.replicate n (8192 : Nat)).sum = 8192 * n := by
  induction n with
  | zero => rfl
  | succ n ih =>
    rw [List.replicate_succ, List.sum_cons, ih, Nat.mul_succ, Nat.add_comm]

theorem pipe_sizes_bounded (total : Nat) :
    ∀ n ∈ pipeSizes total, 0 < n.toNat ∧ n.toNat ≤ 8192 := by
  intro n mem
  rcases List.mem_append.mp mem with full | tail
  · rw [(List.mem_replicate.mp full).2]
    decide
  · split at tail
    · contradiction
    · rw [List.mem_singleton.mp tail, UInt64.toNat_ofNat', Nat.mod_eq_of_lt (by omega)]
      omega

theorem pipe_sizes_sum (total : Nat) :
    ((pipeSizes total).map UInt64.toNat).sum = total := by
  simp only [pipeSizes, List.map_append, List.map_replicate, List.sum_append,
    show (8192 : UInt64).toNat = 8192 by decide, full_blocks]
  split
  · simp only [List.map_nil, List.sum_nil]
    omega
  · rw [List.map_singleton, List.sum_singleton, UInt64.toNat_ofNat', Nat.mod_eq_of_lt (by omega)]
    exact Nat.div_add_mod total 8192

theorem represents_unique (c : UInt64) (total : Nat) (a b : State)
    (ha : Represents c total a) (hb : Represents c total b) : a = b := by
  have fields := ha.1.trans hb.1.symm
  have position := UInt64.toNat_inj.mp (ha.2.trans hb.2.symm)
  cases a
  cases b
  simp only [Count.mk.injEq, UInt64.toNat_inj] at fields
  congr 1 <;> first | exact fields.1 | exact position | exact fields.2

theorem same_sum_same_state (c : UInt64) (xs ys : List UInt64)
    (total : Nat) (s : State) (start : Represents c total s)
    (eq : (xs.map UInt64.toNat).sum = (ys.map UInt64.toNat).sum) :
    xs.foldl (step c) s = ys.foldl (step c) s := by
  have a := run_exact c xs total s start
  rw [eq] at a
  exact represents_unique _ _ _ _ a (run_exact c ys total s start)

theorem expand_increment (c n : UInt64) (total : Nat) (s : State)
    (start : Represents c total s) :
    step c s n = (pipeSizes n.toNat).foldl (step c) s := by
  exact same_sum_same_state c [n] _ total s start (by simp [pipe_sizes_sum])

-- The exact fill and the first byte beyond it have identical reported
-- counts, even when every increment fits in the reader buffer.
theorem pipe_boundary :
    ∃ ns : List UInt64, (∀ n ∈ ns, 0 < n.toNat ∧ n.toNat ≤ 8192) ∧
      let exactFill := ns.foldl (step top) {}
      let over := (ns ++ [1]).foldl (step top) {}
      exactFill.observed = top ∧ over.observed = top ∧
        exactFill.truncated = false ∧ over.truncated = true ∧
        exactFill.position = 0 ∧ over.position = 1 := by
  refine ⟨pipeSizes top.toNat, pipe_sizes_bounded _, ?_⟩
  have start : Represents top 0 {} := by simp [Represents, reference, OutputRetention.advance]
  rw [List.foldl_append, ← expand_increment _ _ _ _ start]
  decide +kernel

end HoiminOracle.SpoolCounter.Word
