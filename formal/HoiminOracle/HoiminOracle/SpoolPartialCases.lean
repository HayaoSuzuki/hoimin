import HoiminOracle.SpoolRingRefinement

namespace HoiminOracle.SpoolPartialWrite

open OutputRetention

structure Input where
  capacity : Nat
  before : List Chunk
  data : Chunk

def exampleInput (c prior size : Nat) : Input :=
  let bytes := (List.range prior).map (· + 1)
  let split := prior / 2
  ⟨c, [bytes.take split, bytes.drop split], (List.range size).map (· + 100)⟩

-- For each small capacity, cover the initial fill and every cursor in
-- a full file. The next chunk can skip more than a whole revolution.
def inputs : List Input :=
  ((List.range 4).flatMap fun c =>
    (List.range (max 1 (2 * c))).flatMap fun prior =>
      (List.range (2 * c + 2)).map (exampleInput c prior)) ++
    [exampleInput 8 1 16, exampleInput 8 6 20, exampleInput 8 6 4,
      exampleInput 8 15 17, exampleInput 16 31 34, exampleInput 16 3 12]

inductive Cut
  | write (accepted : Nat)
  | flush
  | success
  deriving DecidableEq

def cuts (i : Input) : List Cut :=
  let ring := build i.capacity i.before
  let writes := (List.range (min i.capacity i.data.length)).map Cut.write
  let flushes := if pending i.capacity ring i.data false > 0 then [Cut.flush] else []
  writes ++ flushes ++ [.success]

structure Expected where
  file : Chunk
  retained : Nat
  next : Option Nat
  pendingBytes : Nat
  deriving DecidableEq

def acceptedBytes (i : Input) : Cut → Nat
  | .write n => n
  | _ => min i.capacity i.data.length

def predict (i : Input) (cut : Cut) : Expected :=
  let r := build i.capacity i.before
  let file := image i.capacity r i.data (acceptedBytes i cut)
  let done := decide (cut = .success)
  ⟨file, if done then file.length else r.file.length,
    if done then some (advance i.capacity r.position i.data.length) else none,
    pending i.capacity r i.data done⟩

theorem interrupted_extent_covered (i : Input) (cut : Cut)
    (allowed : cut ∈ cuts i) (failed : cut ≠ .success) :
    let e := predict i cut
    e.retained ≤ e.file.length ∧ e.file.length ≤ e.retained + e.pendingBytes ∧ e.next = none := by
  have fits (n : Nat) (eq : cut = .write n) : n ≤ min i.capacity i.data.length := by
    subst cut
    simp only [cuts] at allowed
    split at allowed <;> simp at allowed <;> omega
  have covered := partial_covered i.capacity (build i.capacity i.before) i.data
  cases cut with
  | write n =>
    exact ⟨(covered n (build_valid _ _) (fits n rfl)).1,
      (covered n (build_valid _ _) (fits n rfl)).2, rfl⟩
  | flush =>
    exact ⟨(covered _ (build_valid _ _) (Nat.le_refl _)).1,
      (covered _ (build_valid _ _) (Nat.le_refl _)).2, rfl⟩
  | success => contradiction

def sensitivity : Bool :=
  let gap := predict (exampleInput 4 0 6) (.write 1)
  let wrap := predict (exampleInput 4 3 3) (.write 2)
  let flush := predict (exampleInput 4 1 4) .flush
  let full := predict (exampleInput 4 5 2) (.write 1)
  gap.file == [0, 0, 102] && gap.pendingBytes != gap.file.length &&
    wrap.file == [101, 2, 3, 100] && wrap.retained != wrap.file.length &&
    flush.pendingBytes == 3 && flush.next.isNone &&
    full.pendingBytes == 0 && full.file != (build 4 (exampleInput 4 5 2).before).file

theorem catches_incorrect_images_and_charges : sensitivity = true := by decide +kernel

end HoiminOracle.SpoolPartialWrite
