import HoiminOracle.SpoolPartialWrite
import HoiminOracle.OutputRingFinalizationModel

namespace HoiminOracle.SpoolReversal

open OutputRetention SpoolPartialWrite

structure Swap where
  front : Nat
  back : Nat
  width : Nat
  deriving Repr, DecidableEq

-- block is half the scratch buffer. The caller always supplies at least
-- two scratch bytes. A zero block is excluded by the refinement theorem.
def plan (block left len : Nat) : List Swap :=
  if h : 1 < len ∧ 0 < block then
    let w := min (len / 2) block
    ⟨left, left + len - w, w⟩ :: plan block (left + w) (len - 2 * w)
  else []
termination_by len
decreasing_by omega

def read (file : Chunk) (offset width : Nat) : Chunk :=
  (file.drop offset).take width

-- Both reads precede the first write. The second write uses the
-- original front block, even when the front has already changed.
def swap (file : Chunk) (s : Swap) : Chunk :=
  let front := read file s.front s.width
  let back := read file s.back s.width
  overwrite (overwrite file s.front back.reverse) s.back front.reverse

def execute (file : Chunk) (steps : List Swap) := steps.foldl swap file

private theorem read_at (pre part post : Chunk) :
    read (pre ++ part ++ post) pre.length part.length = part := by
  simp [read, List.append_assoc]

private theorem write_at (pre part post data : Chunk) (same : data.length = part.length) :
    overwrite (pre ++ part ++ post) pre.length data = pre ++ data ++ post := by
  by_cases empty : data = []
  · subst data
    have : part = [] := List.length_eq_zero_iff.mp same.symm
    simp [this, overwrite]
  have le : pre.length ≤ (pre ++ part ++ post).length := by simp
  simp only [overwrite, List.isEmpty_eq_false_iff.mpr empty, Bool.false_eq_true, ↓reduceIte,
    Nat.sub_eq_zero_of_le le, List.replicate_zero, List.append_nil, same]
  rw [← List.length_append, List.drop_left, List.append_assoc pre part, List.take_left]

theorem swap_at (pre a mid b post : Chunk) (eq : b.length = a.length) :
    swap (pre ++ a ++ mid ++ b ++ post) ⟨pre.length, (pre ++ a ++ mid).length, a.length⟩ =
      pre ++ b.reverse ++ mid ++ a.reverse ++ post := by
  have first : read (pre ++ a ++ mid ++ b ++ post) pre.length a.length = a := by
    simp [read, List.append_assoc]
  have last : read (pre ++ a ++ mid ++ b ++ post) (pre ++ a ++ mid).length a.length = b := by
    rw [← eq, read_at]
  have write : overwrite (pre ++ a ++ mid ++ b ++ post) pre.length b.reverse =
      pre ++ b.reverse ++ mid ++ b ++ post := by
    simpa only [List.append_assoc] using write_at pre a (mid ++ b ++ post) b.reverse (by simp [eq])
  have pos : (pre ++ a ++ mid).length = (pre ++ b.reverse ++ mid).length := by simp [eq]
  simp only [swap, first, last, write]
  rw [pos, write_at _ _ _ _ (by simp [eq])]

private theorem split_ends (data : Chunk) (w : Nat) (fits : 2 * w ≤ data.length) :
    ∃ a mid b : Chunk, data = a ++ mid ++ b ∧ a.length = w ∧ b.length = w := by
  let rest := data.drop w
  refine ⟨data.take w, rest.take (rest.length - w), rest.drop (rest.length - w), ?_, ?_, ?_⟩
  · rw [List.append_assoc, List.take_append_drop, List.take_append_drop]
  · simp; omega
  · simp [rest]; omega

theorem execute_range (block : Nat) (positive : 0 < block) (pre data post : Chunk) :
    execute (pre ++ data ++ post) (plan block pre.length data.length) =
      pre ++ data.reverse ++ post := by
  generalize h : data.length = len
  induction len using Nat.strongRecOn generalizing pre data post with
  | ind len ih =>
    rw [plan]
    split
    · let w := min (len / 2) block
      obtain ⟨a, mid, b, rfl, ha, hb⟩ := split_ends data w (by unfold w; omega)
      simp only [List.length_append] at h
      have smaller : mid.length < len := by unfold w at *; omega
      have r := ih mid.length smaller (pre ++ b.reverse) mid (a.reverse ++ post) rfl
      have pos : pre.length + len - w = (pre ++ a ++ mid).length := by simp; omega
      have newLeft : pre.length + w = (pre ++ b.reverse).length := by simp [hb]
      have newLen : len - 2 * w = mid.length := by omega
      have step := swap_at pre a mid b post (hb.trans ha.symm)
      rw [ha] at step
      simp only [execute, List.foldl_cons] at r ⊢
      change List.foldl swap (swap (pre ++ (a ++ mid ++ b) ++ post)
        ⟨pre.length, pre.length + len - w, w⟩) (plan block (pre.length + w) (len - 2 * w)) = _
      rw [pos, newLeft, newLen, ← List.append_assoc pre (a ++ mid) b, ← List.append_assoc pre a mid, step,
        List.append_assoc _ a.reverse post, r]
      simp [List.reverse_append, List.append_assoc]
    · have small : data.length ≤ 1 := by omega
      have self : data.reverse = data := by
        match data with
        | [] | [_] => rfl
        | _ :: _ :: _ => simp at small
      simp [execute, self]

def Safe (block limit : Nat) (s : Swap) : Prop :=
  0 < s.width ∧ s.width ≤ block ∧ s.front + s.width ≤ s.back ∧ s.back + s.width ≤ limit

theorem plan_safe (block left len limit : Nat) (inside : left + len ≤ limit) :
    ∀ s ∈ plan block left len, Safe block limit s ∧ left ≤ s.front := by
  induction len using Nat.strongRecOn generalizing left with
  | ind len ih =>
    rw [plan]
    split
    · let w := min (len / 2) block
      intro s mem
      rcases List.mem_cons.mp mem with rfl | tail
      · simp only [Safe]; omega
      · have inner := ih (len - 2 * w) (by unfold w; omega) (left + w)
          (by unfold w; omega) s tail
        exact ⟨inner.1, Nat.le_trans (Nat.le_add_right _ _) inner.2⟩
    · simp

-- A short write, EOF during a read or a failed seek may leave either
-- block only partly changed. Passing zero for both means no write landed.
def landed (file : Chunk) (s : Swap) (frontBytes backBytes : Nat) : Chunk :=
  let front := read file s.front s.width
  let back := read file s.back s.width
  overwrite (overwrite file s.front (back.reverse.take frontBytes))
    s.back (front.reverse.take backBytes)

theorem landed_length (file : Chunk) (block : Nat) (s : Swap)
    (safe : Safe block file.length s) (a b : Nat) :
    (landed file s a b).length = file.length := by
  obtain ⟨_, _, _, _⟩ := safe
  simp only [landed, overwrite_extent, read, List.length_take, List.length_reverse, List.length_drop]
  repeat' split
  all_goals omega

theorem landed_both (file : Chunk) (s : Swap) :
    landed file s s.width s.width = swap file s := by
  have le (pos : Nat) : (read file pos s.width).reverse.length ≤ s.width := by
    simp [read]
    exact Nat.min_le_left _ _
  simp [landed, swap, List.take_of_length_le (le s.front), List.take_of_length_le (le s.back)]

theorem execute_length (file : Chunk) (block : Nat) (steps : List Swap)
    (safe : ∀ s ∈ steps, Safe block file.length s) :
    (execute file steps).length = file.length := by
  induction steps generalizing file with
  | nil => rfl
  | cons s rest ih =>
    have same : (swap file s).length = file.length := by
      rw [← landed_both]
      exact landed_length _ _ _ (safe s (by simp)) _ _
    exact (ih (swap file s) (by
      rw [same]
      exact fun t ht => safe t (List.mem_cons_of_mem _ ht))).trans same

theorem interrupted_length (file : Chunk) (block : Nat) (before after : List Swap)
    (step : Swap) (safe : ∀ s ∈ before ++ step :: after, Safe block file.length s)
    (a b : Nat) : (landed (execute file before) step a b).length = file.length := by
  have same := execute_length file block before fun s h => safe s (List.mem_append_left _ h)
  exact (landed_length _ block step (by rw [same]; exact safe step (by simp)) a b).trans same

end HoiminOracle.SpoolReversal
