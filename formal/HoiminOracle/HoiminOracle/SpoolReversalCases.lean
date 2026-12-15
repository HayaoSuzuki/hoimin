import HoiminOracle.SpoolFinalization

namespace HoiminOracle.SpoolReversal

open OutputRetention SpoolPartialWrite OutputRingFinalization

structure Transfer where
  writing : Bool
  offset : Nat
  bytes : Chunk
  deriving DecidableEq

def Transfer.apply (t : Transfer) (file : Chunk) (n : Nat) : Chunk :=
  if t.writing then overwrite file t.offset (t.bytes.take n) else file

def applyAll (file : Chunk) : List Transfer → Chunk
  | [] => file
  | t :: rest => applyAll (t.apply file t.bytes.length) rest

def transfers (file : Chunk) : List Swap → List Transfer
  | [] => []
  | s :: rest =>
    let a := read file s.front s.width
    let b := read file s.back s.width
    ⟨false, s.front, a⟩ :: ⟨false, s.back, b⟩ ::
    ⟨true, s.front, b.reverse⟩ :: ⟨true, s.back, a.reverse⟩ ::
    transfers (swap file s) rest

theorem transfers_execute (file : Chunk) (steps : List Swap) :
    applyAll file (transfers file steps) = execute file steps := by
  induction steps generalizing file with
  | nil => rfl
  | cons s rest ih =>
    simp only [transfers, applyAll, Transfer.apply, Bool.false_eq_true, ↓reduceIte,
      List.take_length]
    exact ih (swap file s)

theorem apply_append (file : Chunk) (a b : List Transfer) :
    applyAll file (a ++ b) = applyAll (applyAll file a) b := by
  induction a generalizing file with
  | nil => rfl
  | cons t rest ih => exact ih _

def program (block : Nat) (r : Ring) (marker : Chunk) : List Transfer :=
  transfers r.file (rotation block r.file.length r.position) ++
    if marker.length < r.file.length then [⟨true, 0, marker⟩] else []

theorem program_result (block : Nat) (positive : 0 < block) (r : Ring)
    (fits : r.position ≤ r.file.length) (marker : Chunk) :
    applyAll r.file (program block r marker) = overlay marker (view r) := by
  have len : (view r).length = r.file.length := by
    simp [view]; omega
  rw [program, apply_append, transfers_execute, rotate_view _ positive _ fits, overlay, len]
  split
  · simp only [applyAll, Transfer.apply, ↓reduceIte, List.take_length]
    cases marker <;> simp [overwrite]
  · rfl

structure Input where
  block : Nat
  ring : Ring
  marker : Chunk

def exampleInput (block size pos : Nat) : Input :=
  ⟨block, ⟨(List.range size).map (· + 1), pos⟩, [230, 231, 232]⟩

-- Every cursor up to length seven, then uneven last blocks.
def inputs : List Input :=
  ([1, 2, 8192].flatMap fun block =>
    (List.range 7).flatMap fun n => (List.range (n + 1)).map (exampleInput block (n + 1))) ++
  [exampleInput 3 14 5, exampleInput 4 19 11]

def sensitivity : Bool :=
  let i := exampleInput 2 7 3
  let ts := program i.block i.ring i.marker
  let file := i.ring.file
  let result := applyAll file ts
  result == [230, 231, 232, 7, 1, 2, 3] &&
    applyAll file (transfers file ((rotation i.block file.length i.ring.position).drop 1)
      ++ [⟨true, 0, i.marker⟩]) != result &&
    applyAll file (ts.take 3) == [3, 2, 3, 4, 5, 6, 7] &&
    applyAll file (ts.take 4) == [3, 2, 1, 4, 5, 6, 7] &&
    applyAll file ts.dropLast != result

theorem detects_missing_exchange_and_marker : sensitivity = true := by
  have steps : rotation 2 7 3 =
      [⟨0, 2, 1⟩, ⟨3, 5, 2⟩, ⟨0, 5, 2⟩, ⟨2, 4, 1⟩] := by
    simp [rotation, plan]
  simp only [sensitivity, exampleInput, program, List.length_map, List.length_range, steps]
  decide +kernel

def Within (limit : Nat) (t : Transfer) : Prop :=
  t.offset + t.bytes.length ≤ limit

theorem transfer_bounds (file : Chunk) (block limit : Nat) (steps : List Swap)
    (safe : ∀ s ∈ steps, Safe block limit s) :
    ∀ t ∈ transfers file steps, Within limit t := by
  induction steps generalizing file with
  | nil => simp [transfers]
  | cons s rest ih =>
    have tail := ih (swap file s) (fun b h => safe b (List.mem_cons_of_mem _ h))
    obtain ⟨_, _, disjoint, inside⟩ := safe s (by simp)
    intro t mem
    simp only [transfers, List.mem_cons] at mem
    rcases mem with rfl | rfl | rfl | rfl | h
    all_goals first
      | exact tail _ h
      | simp only [Within, read, List.length_take, List.length_drop, List.length_reverse]; omega

theorem program_bounds (block : Nat) (r : Ring) (fits : r.position ≤ r.file.length)
    (marker : Chunk) : ∀ t ∈ program block r marker, Within r.file.length t := by
  intro t mem
  rcases List.mem_append.mp mem with h | h
  · exact transfer_bounds _ _ _ _ (rotation_safe block _ _ fits) t h
  · split at h
    · have eq := List.mem_singleton.mp h
      subst t
      simp only [Within]; omega
    · contradiction

theorem partial_transfer_length (file : Chunk) (t : Transfer) (n : Nat)
    (safe : Within file.length t) : (t.apply file n).length = file.length := by
  unfold Within at safe
  unfold Transfer.apply
  split
  · rw [overwrite_extent, List.length_take]
    split <;> omega
  · rfl

private theorem applied_length (file : Chunk) (actions : List Transfer)
    (safe : ∀ t ∈ actions, Within file.length t) : (applyAll file actions).length = file.length := by
  induction actions generalizing file with
  | nil => rfl
  | cons t rest ih =>
    have same := partial_transfer_length file t t.bytes.length (safe t (by simp))
    rw [applyAll, ih, same]
    rw [same]
    exact fun u h => safe u (List.mem_cons_of_mem _ h)

theorem program_cut_length (block : Nat) (r : Ring) (fits : r.position ≤ r.file.length)
    (marker : Chunk) (before after : List Transfer) (t : Transfer) (n : Nat)
    (cut : program block r marker = before ++ t :: after) :
    (t.apply (applyAll r.file before) n).length = r.file.length := by
  have safe := program_bounds block r fits marker
  rw [cut] at safe
  have same := applied_length r.file before (fun u h => safe u (List.mem_append_left _ h))
  rw [partial_transfer_length, same]
  rw [same]
  exact safe t (by simp)

end HoiminOracle.SpoolReversal
