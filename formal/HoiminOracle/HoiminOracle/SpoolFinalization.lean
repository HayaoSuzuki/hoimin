import HoiminOracle.SpoolRingRefinement
import HoiminOracle.SpoolReversal

namespace HoiminOracle.SpoolReversal

open OutputRetention SpoolPartialWrite OutputRingFinalization

def rotation (block len pos : Nat) : List Swap :=
  if pos = 0 then [] else
    plan block 0 pos ++ plan block pos (len - pos) ++ plan block 0 len

theorem rotation_safe (block len pos : Nat) (fits : pos ≤ len) :
    ∀ s ∈ rotation block len pos, Safe block len s := by
  unfold rotation
  split
  · simp
  intro s mem
  simp only [List.mem_append] at mem
  rcases mem with (h | h) | h
  · exact (plan_safe block 0 pos len (by omega) s h).1
  · exact (plan_safe block pos (len - pos) len (by omega) s h).1
  · exact (plan_safe block 0 len len (by omega) s h).1

theorem rotate_blocks (block : Nat) (positive : 0 < block) (a b : Chunk) :
    execute (a ++ b) (rotation block (a ++ b).length a.length) = b ++ a := by
  unfold rotation
  split
  · rename_i empty
    simp [List.length_eq_zero_iff.mp empty, execute]
  have first := execute_range block positive [] a b
  have second := execute_range block positive a.reverse b []
  have third := execute_range block positive [] (a.reverse ++ b.reverse) []
  simp only [execute, List.append_nil, List.nil_append, List.length_append, List.length_reverse,
    List.length_nil] at first second third
  simp only [execute, List.foldl_append, List.length_append, Nat.add_sub_cancel_left]
  rw [first, second, third]
  exact rotate_eq_logical_ring a b

theorem rotate_view (block : Nat) (positive : 0 < block) (r : Ring)
    (fits : r.position ≤ r.file.length) :
    execute r.file (rotation block r.file.length r.position) = view r := by
  have h := rotate_blocks block positive (r.file.take r.position) (r.file.drop r.position)
  rw [List.take_append_drop, List.length_take, Nat.min_eq_left fits] at h
  exact h

def finishByFlag (block c : Nat) (truncated : Bool) (marker : Chunk) (r : Ring) : Option Chunk :=
  if truncated = false then some r.file
  else if c = 0 then some []
  else if r.file.length ≠ c then none
  else some (overlay marker (execute r.file (rotation block c r.position)))

-- Keep the count-only decision to compare it with the sticky flag.
def finish (block c observed : Nat) (marker : Chunk) (r : Ring) : Option Chunk :=
  finishByFlag block c (decide (c < observed)) marker r

private theorem build_length (c : Nat) (chunks : List Chunk) :
    (build c chunks).file.length = min c chunks.flatten.length := by
  have h := congrArg List.length (physical_ring_refines_stream c chunks).1
  simp only [view, List.length_append, List.length_drop, List.length_take, keepNewest,
    List.length_reverse] at h
  omega

private theorem before_wrap (c : Nat) (chunks : List Chunk) (small : chunks.flatten.length ≤ c) :
    (build c chunks).file = chunks.flatten := by
  obtain ⟨viewEq, pos⟩ := physical_ring_refines_stream c chunks
  rw [keepNewest_eq_self _ _ small] at viewEq
  have len := build_length c chunks
  rcases Nat.eq_or_lt_of_le small with eq | lt
  · have zero : (build c chunks).position = 0 := by simp [pos, advance, eq]
    simpa [view, zero] using viewEq
  · have endPos : (build c chunks).position = (build c chunks).file.length :=
      (build_valid c chunks).2.1 (by omega)
    simpa [view, endPos] using viewEq

theorem finish_refines_stream (block maximum c : Nat) (positive : 0 < block)
    (marker : Chunk) (chunks : List Chunk)
    (detects : c < maximum ∨ chunks.flatten.length ≤ maximum) :
    let observed := (run maximum c initial chunks).observed
    finish block c observed marker (build c chunks) = some (finalBytes marker c chunks.flatten) := by
  simp only [successful_observed_saturates, finish, finishByFlag, decide_eq_false_iff_not,
    Nat.not_lt, finalBytes]
  by_cases small : chunks.flatten.length ≤ c
  · rw [ite_eq_left (by omega : min maximum chunks.flatten.length ≤ c), ite_eq_left small,
      before_wrap _ _ small]
  rw [ite_eq_right (by omega : ¬min maximum chunks.flatten.length ≤ c), ite_eq_right small]
  by_cases zero : c = 0
  · simp [zero, keepNewest]
  have len : (build c chunks).file.length = c := (build_length _ _).trans (Nat.min_eq_left (by omega))
  have pos : (build c chunks).position ≤ (build c chunks).file.length := by
    rw [len]
    exact Nat.le_of_lt ((build_valid c chunks).2.2 (by omega))
  have rotated := rotate_view block positive (build c chunks) pos
  rw [len, (physical_ring_refines_stream _ _).1] at rotated
  rw [ite_eq_right zero, ite_eq_right (fun ne => ne len), rotated]
  have klen : (keepNewest c chunks.flatten).length = c := by
    simp only [keepNewest, List.length_reverse, List.length_take]
    omega
  rw [overlay, klen]
  split
  · rename_i fits
    have tail : (keepNewest c chunks.flatten).drop marker.length =
        keepNewest (c - marker.length) chunks.flatten := by
      simp only [keepNewest, List.reverse_take, List.reverse_reverse, List.length_reverse,
        List.drop_drop]
      congr 1
      omega
    rw [tail]
  · rfl

open ReduceSpoolWriteBudget ReduceOwnedWriteBudget

-- A zero-growth overwrite skips the budget check. Otherwise both the
-- cached bound and any fresh reading must include this spool's old size.
def Admitted (c limit : Nat) (r : Ring) : List Chunk → Prop
  | [] => True
  | chunk :: rest =>
    let bytes := growth c r.file.length chunk.length
    (bytes = 0 ∨ ∃ upper fresh next,
      r.file.length ≤ upper ∧ r.file.length ≤ fresh ∧
      admit limit upper bytes (some fresh) = some next) ∧
    Admitted c limit (commit c r chunk) rest

theorem admitted_length (c limit : Nat) (chunks : List Chunk) (r : Ring)
    (valid : Valid c r) (small : r.file.length < limit) (ok : Admitted c limit r chunks) :
    (chunks.foldl (commit c) r).file.length < limit := by
  induction chunks generalizing r with
  | nil => exact small
  | cons chunk rest ih =>
    rw [Admitted] at ok
    apply ih _ (commit_valid _ _ _ valid) _ ok.2
    rw [commit, successful_extent _ _ _ valid]
    rcases ok.1 with none | ⟨upper, fresh, next, old, seen, allowed⟩
    · rw [none, Nat.add_zero]
      exact small
    · simp only [admit, Option.bind_some] at allowed
      split at allowed
      · omega
      · split at allowed <;> first | omega | contradiction

theorem budgeted_finish (block maximum c limit : Nat) (positive : 0 < block)
    (marker : Chunk) (chunks : List Chunk) (nonzero : 0 < limit) (bounded : limit ≤ maximum)
    (ok : Admitted c limit {} chunks) :
    let observed := (run maximum c initial chunks).observed
    finish block c observed marker (build c chunks) = some (finalBytes marker c chunks.flatten) ∧
      min observed c = min c chunks.flatten.length := by
  have extent : (build c chunks).file.length < limit :=
    admitted_length c limit chunks {} (build_valid c []) nonzero ok
  rw [build_length] at extent
  refine ⟨finish_refines_stream _ _ _ positive _ _ (by omega), ?_⟩
  rw [successful_observed_saturates]
  omega

-- A scaled counterexample isolates the need for the detection premise
-- without assuming that an OS can actually create a maximum-sized file.
theorem saturation_can_hide_wrap :
    let chunks := [[1, 2, 3, 4]]
    let r := build 3 chunks
    let observed := (run 3 3 initial chunks).observed
    finish 1 3 observed [] r = some [4, 2, 3] ∧
    finalBytes [] 3 chunks.flatten = [2, 3, 4] := by decide +kernel

end HoiminOracle.SpoolReversal
