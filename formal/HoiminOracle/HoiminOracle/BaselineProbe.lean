import HoiminOracle.BaselineDecoder

namespace HoiminOracle.BaselineOutput.Utf8

-- Model the width dispatch and error lengths in core::str::validations.
-- The probe looks at one candidate scalar, including its first bad byte.
-- The caller retries that byte when the reported width excludes it.
inductive Probe where
  | scalar (width value : Nat)
  | invalid (width : Nat)
  | incomplete
  deriving Repr, DecidableEq

def tailByte (b : Nat) : Bool := decide (0x80 ≤ b ∧ b ≤ 0xbf)

def second3 (a b : Nat) : Bool :=
  decide ((a = 0xe0 ∧ 0xa0 ≤ b ∧ b ≤ 0xbf) ∨
    (0xe1 ≤ a ∧ a ≤ 0xec ∧ 0x80 ≤ b ∧ b ≤ 0xbf) ∨
    (a = 0xed ∧ 0x80 ≤ b ∧ b ≤ 0x9f) ∨
    (0xee ≤ a ∧ a ≤ 0xef ∧ 0x80 ≤ b ∧ b ≤ 0xbf))

def second4 (a b : Nat) : Bool :=
  decide ((a = 0xf0 ∧ 0x90 ≤ b ∧ b ≤ 0xbf) ∨
    (0xf1 ≤ a ∧ a ≤ 0xf3 ∧ 0x80 ≤ b ∧ b ≤ 0xbf) ∨
    (a = 0xf4 ∧ 0x80 ≤ b ∧ b ≤ 0x8f))

def follow (seen payload left : Nat) (accept : Nat → Bool) : Bytes → Probe
  | [] => .incomplete
  | b :: rest =>
    if accept b then
      let v := payload * 64 + b % 64
      if left = 1 then .scalar (seen + 1) v
      else follow (seen + 1) v (left - 1) tailByte rest
    else .invalid seen

def probe (a : Nat) (rest : Bytes) : Probe :=
  if a < 128 then .scalar 1 a
  else if 194 ≤ a ∧ a ≤ 223 then follow 1 (a % 32) 1 tailByte rest
  else if 224 ≤ a ∧ a ≤ 239 then follow 1 (a % 16) 2 (second3 a) rest
  else if 240 ≤ a ∧ a ≤ 244 then follow 1 (a % 8) 3 (second4 a) rest
  else .invalid 1

def emit (x : Nat) (r : Batch) : Batch := ⟨x :: r.text, r.pending⟩

def Agrees (input : Bytes) (r : Batch) : Probe → Prop
  | .scalar n v => 0 < n ∧ n ≤ input.length ∧ n ≤ 4 ∧
      r = emit v (scan .empty (input.drop n))
  | .invalid n => 0 < n ∧ n ≤ input.length ∧ n ≤ 3 ∧
      r = emit replacement (scan .empty (input.drop n))
  | .incomplete => 0 < input.length ∧ input.length ≤ 3 ∧
      r.text = [] ∧ r.pending.raw = input

private theorem follow_correct (rest prior : Bytes) (v lo hi n : Nat) (accept : Nat → Bool)
    (matchesRange : ∀ b, accept b = true ↔ lo ≤ b ∧ b ≤ hi)
    (bounds : 128 ≤ lo ∧ hi ≤ 191)
    (width : 0 < prior.length ∧ 0 < n ∧ prior.length + n ≤ 4) :
    Agrees (prior ++ rest) (scan (.more prior v lo hi n) rest)
      (follow prior.length v n accept rest) := by
  induction rest generalizing prior v lo hi n accept with
  | nil =>
    simp only [follow, Agrees, scan, Pending.raw, List.append_nil]
    exact ⟨width.1, by omega, trivial, trivial⟩
  | cons b rest ih =>
    rw [follow, scan, feed]
    simp only [matchesRange]
    split
    · rename_i valid
      have bits : b % 64 = b - 128 := by omega
      rw [bits]
      split
      · rename_i last
        simp only [Agrees, List.length_append, List.length_cons, List.singleton_append, emit]
        exact ⟨by omega, by omega, by omega, by simp⟩
      · have step := ih (prior ++ [b]) (v * 64 + (b - 128)) 128 191 (n - 1) tailByte
          (by simp [tailByte]) (by decide) (by simp; omega)
        simpa [List.append_assoc] using step
    · refine ⟨width.1, by simp, by omega, ?_⟩
      rw [List.drop_left]
      simp [scan, feed, emit]

theorem probe_correct (a : Nat) (rest : Bytes) :
    Agrees (a :: rest) (scan .empty (a :: rest)) (probe a rest) := by
  rw [probe, scan, feed, lead]
  split
  · simp [Agrees, emit]
  split
  · rw [show a % 32 = a - 192 by omega]
    exact follow_correct rest [a] _ 128 191 1 tailByte (by simp [tailByte])
      (by decide) (by simp)
  split
  · rw [show a % 16 = a - 224 by omega]
    apply follow_correct rest [a] _ (if a = 224 then 160 else 128)
      (if a = 237 then 159 else 191) 2
    · intro b
      simp only [second3, decide_eq_true_eq]
      split <;> split <;> omega
    · split <;> split <;> omega
    · simp
  split
  · rw [show a % 8 = a - 240 by omega]
    apply follow_correct rest [a] _ (if a = 240 then 144 else 128)
      (if a = 244 then 143 else 191) 3
    · intro b
      simp only [second4, decide_eq_true_eq]
      split <;> split <;> omega
    · split <;> split <;> omega
    · simp
  · simp [Agrees, emit]

end HoiminOracle.BaselineOutput.Utf8
