import HoiminOracle.SpoolRingRefinement

namespace HoiminOracle.SpoolPartialWrite.Cursor

open OutputRetention

-- At an exact boundary the next logical byte is zero, but the file
-- descriptor is still just past the last byte written.
def physical (c : Nat) (r : Ring) : Nat :=
  if c = 0 then 0 else if r.position = 0 then r.file.length else r.position

structure Trace where
  offset : Nat
  seeks : List Nat
  deriving DecidableEq

def align (pos target offset : Nat) : Trace :=
  if target ≠ pos ∨ pos = 0 then ⟨target, [target]⟩ else ⟨offset, []⟩

theorem align_offset (c : Nat) (r : Ring) (target : Nat) (positive : 0 < c) :
    (align r.position target (physical c r)).offset = target := by
  unfold align
  split
  · rfl
  · rename_i skip
    simp at skip
    simp [physical, skip.1, skip.2, Nat.ne_of_gt positive]

-- A failed write at the very start of the second segment has already
-- sought back to zero. An exact fill without a second segment has not.
def trace (c : Nat) (r : Ring) (size accepted : Nat) : Trace :=
  let keep := min c size
  if keep = 0 then ⟨physical c r, []⟩ else
    let first := align r.position (start c r.position size) (physical c r)
    let room := c - first.offset
    if room < keep ∧ room ≤ accepted then
      ⟨accepted - room, first.seeks ++ [0]⟩
    else ⟨first.offset + accepted, first.seeks⟩

theorem partial_offset (c : Nat) (r : Ring) (size n : Nat) (positive : 0 < min c size)
    (fits : n ≤ min c size) :
    let k := min c size
    let pos := start c r.position size
    let offset := (trace c r size n).offset
    offset ≤ c ∧
      (offset = if c < pos + k ∧ c ≤ pos + n then pos + n - c else pos + n) := by
  have inside := start_bound c r.position size (by omega)
  simp only [trace, Nat.ne_of_gt positive, ↓reduceIte, align_offset c r _ (by omega)]
  split <;> simp only <;> split <;> omega

theorem successful_cursor (c : Nat) (r : Ring) (chunk : Chunk) (valid : Valid c r) :
    (trace c r chunk.length (min c chunk.length)).offset = physical c (commit c r chunk) := by
  by_cases zero : c = 0
  · simp [zero, trace, physical]
  by_cases empty : chunk.length = 0
  · simp only [trace, empty, Nat.min_zero, ↓reduceIte, physical, zero,
      commit, image, List.take_zero, List.take_nil, List.drop_nil, advance,
      Nat.add_zero, Nat.mod_eq_of_lt (valid.2.2 (by omega))]
    rfl
  let k := min c chunk.length
  let pos := start c r.position chunk.length
  have positive : 0 < k := by unfold k; omega
  have inside : pos < c := start_bound _ _ _ (by omega)
  have bound : k ≤ c := Nat.min_le_left _ _
  have offset := (partial_offset c r chunk.length k positive (Nat.le_refl _)).2
  have next : advance c r.position chunk.length = (pos + k) % c := by
    have add : advance c r.position chunk.length = advance c pos k := by
      unfold pos start k
      rw [advance_assoc, show chunk.length - c + min c chunk.length = chunk.length by omega]
    rw [add, advance, ite_eq_right zero]
  change (trace c r chunk.length k).offset = _
  rw [offset, physical, ite_eq_right zero, commit]
  simp only [next, image_extent _ _ _ _ (Nat.le_refl _),
    show min c chunk.length ≠ 0 from Nat.ne_of_gt positive, ↓reduceIte]
  change (if c < pos + k ∧ c ≤ pos + k then pos + k - c else pos + k) =
    if (pos + k) % c = 0 then max r.file.length (min c (pos + k)) else (pos + k) % c
  have bounded := valid.1
  by_cases short : pos + k < c
  · rw [Nat.mod_eq_of_lt short]
    split <;> split <;> omega
  · rw [Nat.mod_eq_sub_mod (by omega : c ≤ pos + k), Nat.mod_eq_of_lt (by omega : pos + k - c < c)]
    split <;> split <;> omega

end HoiminOracle.SpoolPartialWrite.Cursor
