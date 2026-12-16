import HoiminOracle.BaselineValidate
import HoiminOracle.BaselineStream

namespace HoiminOracle.BaselineOutput.Utf8

structure Decoded where
  text : Scalars
  consumed : Nat
  deriving DecidableEq, Repr

-- Mirror decode_prefix: copy the valid run, consume one reported
-- error, retry the remaining slice. Only true EOF flushes a short suffix.
private def retry (eof : Bool) : Nat → Bytes → Decoded
  | 0, _ | _, [] => ⟨[], 0⟩
  | fuel + 1, a :: rest =>
    let bytes := a :: rest
    let r := validate bytes
    match r.stop with
    | .complete => ⟨r.text, bytes.length⟩
    | .incomplete =>
      if eof then ⟨r.text ++ [replacement], bytes.length⟩ else ⟨r.text, r.validUpTo⟩
    | .invalid n =>
      let used := r.validUpTo + n
      let tail := retry eof fuel (bytes.drop used)
      ⟨r.text ++ replacement :: tail.text, used + tail.consumed⟩

def decodePrefix (eof : Bool) (input : Bytes) : Decoded := retry eof input.length input

def expected (eof : Bool) (bytes : Bytes) : Decoded :=
  let r := part eof bytes
  ⟨r.text, bytes.length - r.pending.raw.length⟩

private theorem after_error (bytes : Bytes) (eof : Bool) (text : Scalars) (used : Nat)
    (fits : used ≤ bytes.length)
    (step : scan .empty bytes =
      ⟨text ++ replacement :: (scan .empty (bytes.drop used)).text,
        (scan .empty (bytes.drop used)).pending⟩) :
    let tail := expected eof (bytes.drop used)
    expected eof bytes = ⟨text ++ replacement :: tail.text, used + tail.consumed⟩ := by
  obtain ⟨_, raw, eq, _⟩ := part_covers false (bytes.drop used)
  have size := congrArg List.length eq
  simp only [part, Bool.false_eq_true, ↓reduceIte, List.length_append, List.length_drop] at size
  cases eof
  · simp [expected, part, step]
    omega
  · simp [expected, part, decode, step, Pending.raw, List.append_assoc]
    omega

private theorem at_end (bytes : Bytes) (eof : Bool) (text : Scalars) (used : Nat)
    (pos : used < bytes.length) (same : (scan .empty bytes).text = text)
    (suffix : (scan .empty bytes).pending.raw = bytes.drop used) :
    expected eof bytes =
      if eof then ⟨text ++ [replacement], bytes.length⟩ else ⟨text, used⟩ := by
  have last : flush (scan .empty bytes).pending = [replacement] := by
    cases h : (scan .empty bytes).pending with
    | more => rfl
    | empty =>
      rw [h, Pending.raw] at suffix
      have len := congrArg List.length suffix
      rw [List.length_nil, List.length_drop] at len
      omega
  cases eof
  · simp [expected, part, same, suffix]
    omega
  · simp [expected, part, decode, same, last, Pending.raw]

private theorem retry_correct (fuel : Nat) (eof : Bool) (bytes : Bytes) (enough : bytes.length ≤ fuel) :
    retry eof fuel bytes = expected eof bytes := by
  induction fuel generalizing bytes with
  | zero =>
    have nil : bytes = [] := by simpa using enough
    subst bytes
    cases eof <;> rfl
  | succ fuel ih =>
    cases bytes with
    | nil => cases eof <;> rfl
    | cons a rest =>
      have ok := validate_correct (a :: rest)
      rw [retry]
      simp only [Correct] at ok
      dsimp only
      cases h : (validate (a :: rest)).stop with
      | complete =>
        rw [h] at ok
        cases eof <;> simp [expected, part, decode, ok.2, flush, Pending.raw]
      | incomplete =>
        rw [h] at ok
        exact (at_end _ _ _ _ ok.1 ok.2.2.1 ok.2.2.2).symm
      | invalid n =>
        rw [h] at ok
        obtain ⟨pos, _, fits, eq⟩ := ok
        simp only
        rw [ih _ (by rw [List.length_drop]; omega)]
        exact (after_error _ _ _ _ fits eq).symm

theorem decodePrefix_exact (eof : Bool) (bytes : Bytes) :
    decodePrefix eof bytes = expected eof bytes :=
  retry_correct _ _ _ (Nat.le_refl _)

theorem lossy (bytes : Bytes) :
    decodePrefix true bytes = ⟨decode bytes, bytes.length⟩ := by
  rw [decodePrefix_exact]
  rfl

theorem retains_suffix (eof : Bool) (bytes : Bytes) :
    bytes.drop (decodePrefix eof bytes).consumed = (part eof bytes).pending.raw := by
  rw [decodePrefix_exact]
  obtain ⟨_, raw, eq, _⟩ := part_covers eof bytes
  change bytes.drop (bytes.length - (part eof bytes).pending.raw.length) =
    (part eof bytes).pending.raw
  have len := congrArg List.length eq
  rw [List.length_append] at len
  rw [len, Nat.add_sub_cancel]
  exact (congrArg (List.drop raw.length) eq).trans List.drop_left

end HoiminOracle.BaselineOutput.Utf8
