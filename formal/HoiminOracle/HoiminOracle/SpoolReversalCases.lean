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

end HoiminOracle.SpoolReversal
