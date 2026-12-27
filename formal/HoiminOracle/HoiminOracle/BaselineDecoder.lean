import Std

namespace HoiminOracle.BaselineOutput

abbrev Bytes := List Nat
abbrev Scalars := List Nat

def replacement : Nat := 0xfffd

-- A partial scalar remembers its original bytes, payload, the next
-- continuation interval and how many continuations are still required.
inductive Pending where
  | empty
  | more (bytes : Bytes) (value low high left : Nat)
  deriving DecidableEq, Repr

def Pending.raw : Pending → Bytes
  | .empty => []
  | .more bytes .. => bytes

structure Batch where
  text : Scalars
  pending : Pending
  deriving DecidableEq, Repr

def lead (b : Nat) : Batch :=
  if b < 0x80 then ⟨[b], .empty⟩
  else if 0xc2 ≤ b ∧ b ≤ 0xdf then
    ⟨[], .more [b] (b - 0xc0) 0x80 0xbf 1⟩
  else if 0xe0 ≤ b ∧ b ≤ 0xef then
    ⟨[], .more [b] (b - 0xe0) (if b = 0xe0 then 0xa0 else 0x80)
      (if b = 0xed then 0x9f else 0xbf) 2⟩
  else if 0xf0 ≤ b ∧ b ≤ 0xf4 then
    ⟨[], .more [b] (b - 0xf0) (if b = 0xf0 then 0x90 else 0x80)
      (if b = 0xf4 then 0x8f else 0xbf) 3⟩
  else ⟨[replacement], .empty⟩

def feed (p : Pending) (b : Nat) : Batch :=
  match p with
  | .empty => lead b
  | .more bytes value low high left =>
    if low ≤ b ∧ b ≤ high then
      let v := value * 64 + (b - 0x80)
      if left = 1 then ⟨[v], .empty⟩
      else ⟨[], .more (bytes ++ [b]) v 0x80 0xbf (left - 1)⟩
    else
      -- The bad continuation starts a fresh attempt at the same byte.
      let next := lead b
      ⟨replacement :: next.text, next.pending⟩

def scan (p : Pending) : Bytes → Batch
  | [] => ⟨[], p⟩
  | b :: rest =>
    let first := feed p b
    let tail := scan first.pending rest
    ⟨first.text ++ tail.text, tail.pending⟩

def flush (p : Pending) : Scalars :=
  match p with
  | .empty => []
  | .more .. => [replacement]

def decode (bytes : Bytes) : Scalars :=
  let result := scan .empty bytes
  result.text ++ flush result.pending

theorem scan_append (p : Pending) (a b : Bytes) :
    scan p (a ++ b) =
      let first := scan p a
      let last := scan first.pending b
      ⟨first.text ++ last.text, last.pending⟩ := by
  induction a generalizing p with
  | nil => simp [scan]
  | cons x xs ih => simp only [List.cons_append, scan, ih, List.append_assoc]

def Valid (p : Pending) : Prop :=
  (match p with
    | .empty => True
    | .more bytes _ _ _ left => 0 < bytes.length ∧ 0 < left ∧ bytes.length + left ≤ 4) ∧
  scan .empty p.raw = ⟨[], p⟩

theorem empty_valid : Valid .empty := ⟨trivial, rfl⟩

theorem pending_bound (p : Pending) (ok : Valid p) : p.raw.length ≤ 3 := by
  cases p with
  | empty => decide
  | more bytes v lo hi n =>
    change bytes.length ≤ 3
    have h : 0 < bytes.length ∧ 0 < n ∧ bytes.length + n ≤ 4 := ok.1
    omega

def Covers (input : Bytes) (r : Batch) : Prop :=
  Valid r.pending ∧ ∃ used : Bytes, input = used ++ r.pending.raw ∧ (r.text = [] ↔ used = [])

private theorem lead_covers (b : Nat) : Covers [b] (lead b) := by
  have scanOne : scan .empty [b] = lead b := by simp [scan, feed]
  unfold lead at scanOne ⊢
  split <;> rename_i h
  · exact ⟨empty_valid, [b], rfl, by simp⟩
  · rw [ite_eq_right h] at scanOne
    split
    · rename_i h2
      rw [ite_eq_left h2] at scanOne
      exact ⟨⟨by simp, scanOne⟩, [], rfl, by simp⟩
    · rename_i h2
      rw [ite_eq_right h2] at scanOne
      split
      · rename_i h3
        rw [ite_eq_left h3] at scanOne
        exact ⟨⟨by simp, scanOne⟩, [], rfl, by simp⟩
      · rename_i h3
        rw [ite_eq_right h3] at scanOne
        split
        · rename_i h4
          rw [ite_eq_left h4] at scanOne
          exact ⟨⟨by simp, scanOne⟩, [], rfl, by simp⟩
        · exact ⟨empty_valid, [b], rfl, by simp⟩

theorem feed_covers (p : Pending) (b : Nat) (ok : Valid p) :
    Covers (p.raw ++ [b]) (feed p b) := by
  cases p with
  | empty => exact lead_covers b
  | more bytes v lo hi n =>
    have size : 0 < bytes.length ∧ 0 < n ∧ bytes.length + n ≤ 4 := ok.1
    have replay := scan_append .empty (Pending.more bytes v lo hi n).raw [b]
    rw [ok.2] at replay
    simp only [scan, List.nil_append, List.append_nil, Pending.raw, feed] at replay ⊢
    split
    · rename_i cont
      rw [ite_eq_left cont] at replay
      split
      · exact ⟨empty_valid, bytes ++ [b], by simp [Pending.raw], by simp⟩
      · rename_i more
        rw [ite_eq_right more] at replay
        refine ⟨⟨?_, replay⟩, [], rfl, by simp⟩
        simp only [List.length_append, List.length_cons, List.length_nil]
        omega
    · obtain ⟨valid, used, h, _⟩ := lead_covers b
      refine ⟨valid, bytes ++ used, ?_, ?_⟩
      · exact (congrArg (bytes ++ ·) h).trans (List.append_assoc _ _ _).symm
      · have ne : bytes ≠ [] := List.ne_nil_of_length_pos size.1
        simp [ne]

theorem scan_covers (p : Pending) (input : Bytes) (ok : Valid p) :
    Covers (p.raw ++ input) (scan p input) := by
  induction input generalizing p with
  | nil => exact ⟨ok, [], by simp [scan], by simp [scan]⟩
  | cons b rest ih =>
    obtain ⟨valid, first, one, silent⟩ := feed_covers p b ok
    obtain ⟨last, tail, two, quiet⟩ := ih _ valid
    simp only [scan]
    refine ⟨last, first ++ tail, ?_, ?_⟩
    · rw [← List.singleton_append, ← List.append_assoc, one, List.append_assoc, two,
        List.append_assoc]
    · simp only [List.append_eq_nil_iff, silent, quiet]

theorem rescan (p : Pending) (input : Bytes) (ok : Valid p) :
    scan .empty (p.raw ++ input) = scan p input := by
  rw [scan_append, ok.2]
  simp

theorem stable_prefix (a b : Bytes) :
    let r := scan .empty a
    decode (a ++ b) = r.text ++ decode (r.pending.raw ++ b) := by
  have good := (scan_covers .empty a empty_valid).1
  simp only [decode, rescan _ b good]
  rw [scan_append .empty a b]
  simp [List.append_assoc]

def Scalar (v : Nat) : Prop := v ≤ 0x10ffff ∧ (v < 0xd800 ∨ 0xdfff < v)

-- Bounds on the payload before the next continuation. The special
-- second-byte ranges keep surrogates and out-of-range values out.
def InRange : Pending → Prop
  | .empty => True
  | .more _ v lo hi left =>
    0x80 ≤ lo ∧ hi ≤ 0xbf ∧
      ((left = 1 ∧ 2 ≤ v ∧ v < 17408 ∧ (v < 864 ∨ 896 ≤ v)) ∨
       (left = 2 ∧ v < 272 ∧ (v = 0 → 0xa0 ≤ lo) ∧ (v = 13 → hi ≤ 0x9f)) ∨
       (left = 3 ∧ v ≤ 4 ∧ (v = 0 → 0x90 ≤ lo) ∧ (v = 4 → hi ≤ 0x8f)))

def Sound (r : Batch) : Prop := InRange r.pending ∧ ∀ x ∈ r.text, Scalar x

private theorem lead_sound (b : Nat) : Sound (lead b) := by
  unfold lead
  split
  · simp [Sound, Scalar, InRange]; omega
  split
  · simp [Sound, InRange]; omega
  split
  · simp only [Sound, InRange, List.not_mem_nil, false_implies, implies_true, and_true]
    split <;> split <;> simp <;> omega
  split
  · simp only [Sound, InRange, List.not_mem_nil, false_implies, implies_true, and_true]
    split <;> split <;> simp <;> omega
  · simp [Sound, Scalar, InRange, replacement]

theorem feed_sound (p : Pending) (b : Nat) (ok : InRange p) : Sound (feed p b) := by
  cases p with
  | empty => exact lead_sound b
  | more bytes v lo hi n =>
    simp only [InRange] at ok
    simp only [feed]
    split
    · split
      · simp [Sound, InRange, Scalar]
        omega
      · simp [Sound, InRange]
        omega
    · obtain ⟨bounds, good⟩ := lead_sound b
      refine ⟨bounds, fun x h => ?_⟩
      rcases List.mem_cons.mp h with rfl | tail
      · simp [Scalar, replacement]
      · exact good x tail

theorem scan_sound (p : Pending) (input : Bytes) (ok : InRange p) : Sound (scan p input) := by
  induction input generalizing p with
  | nil => exact ⟨ok, by simp [scan]⟩
  | cons b rest ih =>
    obtain ⟨bounds, first⟩ := feed_sound p b ok
    obtain ⟨last, tail⟩ := ih _ bounds
    refine ⟨last, fun x h => ?_⟩
    exact (List.mem_append.mp h).elim (first x) (tail x)

theorem decode_scalars (input : Bytes) : ∀ x ∈ decode input, Scalar x := by
  intro x h
  rcases List.mem_append.mp h with body | eof
  · exact (scan_sound .empty input trivial).2 x body
  · unfold flush at eof
    split at eof
    · contradiction
    · rw [List.mem_singleton.mp eof]
      simp [Scalar, replacement]

end HoiminOracle.BaselineOutput
