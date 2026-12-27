import HoiminOracle.SpoolCounter

namespace HoiminOracle.SpoolCounter.Word

open OutputRetention

def top : UInt64 := 18446744073709551615

theorem top_value : top.toNat = 2^64 - 1 := by decide +kernel

def subSat (x y : UInt64) : UInt64 := if y ≤ x then x - y else 0

def addSat (x y : UInt64) : UInt64 := if y ≤ top - x then x + y else top

theorem subSat_exact (x y : UInt64) : (subSat x y).toNat = x.toNat - y.toNat := by
  unfold subSat
  split
  · exact UInt64.toNat_sub_of_le _ _ (by assumption)
  · rename_i h
    rw [UInt64.le_iff_toNat_le] at h
    rw [UInt64.toNat_zero]
    omega

theorem bounded (x : UInt64) : x.toNat ≤ top.toNat := by
  rw [top_value]
  have := x.toNat_lt
  omega

theorem addSat_exact (x y : UInt64) :
    (addSat x y).toNat = saturatingAdd top.toNat x.toNat y.toNat := by
  have cap := bounded x
  have rem := UInt64.toNat_sub_of_le top x (UInt64.le_iff_toNat_le.mpr cap)
  unfold addSat saturatingAdd
  simp only [UInt64.le_iff_toNat_le, rem]
  split
  · rw [UInt64.toNat_add, Nat.mod_eq_of_lt (by have := top.toNat_lt; omega)]
    omega
  · omega

-- Rust calls advance_ring only for positive capacities. Keep the
-- zero-capacity branch of write_ring here to exclude division by zero.
def moveCursor (c pos amount : UInt64) : UInt64 :=
  if c = 0 then 0 else
    let delta := amount % c
    if c - delta ≤ pos then pos - (c - delta) else pos + delta

theorem move_exact (c pos amount : UInt64) (inside : c ≠ 0 → pos < c) :
    (moveCursor c pos amount).toNat = advance c.toNat pos.toNat amount.toNat := by
  by_cases zero : c = 0
  · simp [zero, moveCursor, advance]
  have posLt := UInt64.lt_iff_toNat_lt.mp (inside zero)
  have positive : 0 < c.toNat := by omega
  have small : (amount % c).toNat < c.toNat := by
    rw [UInt64.toNat_mod]
    exact Nat.mod_lt _ positive
  have room := UInt64.toNat_sub_of_le c (amount % c)
    (UInt64.le_iff_toNat_le.mpr (Nat.le_of_lt small))
  simp only [moveCursor, zero, ↓reduceIte, advance, Nat.ne_of_gt positive]
  rw [← Nat.add_mod_mod, ← UInt64.toNat_mod]
  split
  · rename_i wrap
    rw [UInt64.toNat_sub_of_le _ _ wrap, room]
    rw [UInt64.le_iff_toNat_le, room] at wrap
    rw [Nat.mod_eq_sub_mod (by omega), Nat.mod_eq_of_lt (by omega)]
    omega
  · rename_i noWrap
    rw [UInt64.le_iff_toNat_le, room] at noWrap
    have below : pos.toNat + (amount % c).toNat < c.toNat := by omega
    rw [UInt64.toNat_add, Nat.mod_eq_of_lt (Nat.lt_trans below c.toNat_lt), Nat.mod_eq_of_lt below]

structure State where
  observed : UInt64 := 0
  position : UInt64 := 0
  truncated : Bool := false

def step (c : UInt64) (s : State) (n : UInt64) : State :=
  ⟨addSat s.observed n, moveCursor c s.position n,
    s.truncated || decide (subSat c s.observed < n)⟩

def Represents (c : UInt64) (total : Nat) (s : State) : Prop :=
  Count.mk s.observed.toNat s.truncated = reference top.toNat c.toNat total ∧
    s.position.toNat = advance c.toNat 0 total

theorem step_exact (c : UInt64) (s : State) (n : UInt64) (total : Nat)
    (h : Represents c total s) : Represents c (total + n.toNat) (step c s n) := by
  have inside : c ≠ 0 → s.position < c := by
    intro ne
    have pos : 0 < c.toNat := by
      have nz : c.toNat ≠ 0 := fun eq => ne (UInt64.toNat_inj.mp eq)
      omega
    rw [UInt64.lt_iff_toNat_lt, h.2, advance, ite_eq_right (by omega)]
    exact Nat.mod_lt _ pos
  constructor
  · rw [← add_exact _ _ _ _ (bounded c), ← h.1]
    simp only [step, add, addSat_exact, UInt64.lt_iff_toNat_lt, subSat_exact]
  · simp only [step, move_exact c _ n inside, h.2, advance_assoc]

theorem run_exact (c : UInt64) (ns : List UInt64) (total : Nat) (s : State)
    (h : Represents c total s) :
    Represents c (total + (ns.map UInt64.toNat).sum) (ns.foldl (step c) s) := by
  induction ns generalizing s total with
  | nil => exact h
  | cons n rest ih =>
    rw [List.foldl_cons, List.map_cons, List.sum_cons, ← Nat.add_assoc]
    exact ih _ _ (step_exact _ _ _ _ h)

open SpoolPartialWrite SpoolReversal

-- The arithmetic trace is given only the lengths of received chunks.
-- Reinsert its actual word-sized cursor into the file before rotation.
theorem finalization (c : UInt64) (ns : List UInt64) (chunks : List Chunk)
    (lengths : ns.map UInt64.toNat = chunks.map List.length)
    (block : Nat) (positive : 0 < block) (marker : Chunk) :
    let s := ns.foldl (step c) {}
    let r := build c.toNat chunks
    s.observed.toNat = min top.toNat chunks.flatten.length ∧
      min s.observed.toNat c.toNat = r.file.length ∧
      finishByFlag block c.toNat s.truncated marker { r with position := s.position.toNat } =
        some (finalBytes marker c.toNat chunks.flatten) := by
  have result := run_exact c ns 0 {} (by simp [Represents, reference, advance])
  rw [lengths, ← List.length_flatten, Nat.zero_add] at result
  have count := result.1
  simp only [reference, Count.mk.injEq] at count
  have pos := result.2.trans (physical_ring_refines_stream c.toNat chunks).2.symm
  have bytes := congrArg List.length (physical_ring_refines_stream c.toNat chunks).1
  simp only [view, List.length_append, List.length_drop, List.length_take,
    keepNewest, List.length_reverse] at bytes
  refine ⟨count.1, ?_, ?_⟩
  · have := bounded c
    omega
  · have finished := (finish_all_streams top.toNat c.toNat block marker chunks
        (bounded c) positive).2.2
    rw [collect_exact _ _ _ (bounded c)] at finished
    simp only [pos, count.2]
    exact finished

end HoiminOracle.SpoolCounter.Word
