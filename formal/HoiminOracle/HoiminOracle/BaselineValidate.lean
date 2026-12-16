import HoiminOracle.BaselineProbe

namespace HoiminOracle.BaselineOutput.Utf8

inductive Stop where
  | complete
  | invalid (errorLen : Nat)
  | incomplete
  deriving DecidableEq, Repr

structure Validation where
  validUpTo : Nat
  text : Scalars
  stop : Stop
  deriving DecidableEq, Repr

def Validation.prepend (n v : Nat) (tail : Validation) : Validation :=
  ⟨n + tail.validUpTo, v :: tail.text, tail.stop⟩

theorem shorter {a n v : Nat} {rest : Bytes} (h : probe a rest = .scalar n v) :
    ((a :: rest).drop n).length < (a :: rest).length := by
  have pos := probe_correct a rest
  rw [h, Agrees] at pos
  rw [List.length_drop]
  omega

-- Each successful probe advances by at least one byte.
def validate (bytes : Bytes) : Validation :=
  match bytes with
  | [] => ⟨0, [], .complete⟩
  | a :: rest =>
    match _h : probe a rest with
    | .invalid n => ⟨0, [], .invalid n⟩
    | .incomplete => ⟨0, [], .incomplete⟩
    | .scalar n v => (validate ((a :: rest).drop n)).prepend n v
termination_by bytes.length
decreasing_by exact shorter _h

-- A definite error advances past the valid prefix and exactly the
-- reported bad bytes. Incomplete input must preserve the entire suffix.
def Correct (bytes : Bytes) (r : Validation) : Prop :=
  let s := scan .empty bytes
  match r.stop with
  | .complete => r.validUpTo = bytes.length ∧ s = ⟨r.text, .empty⟩
  | .invalid n =>
    let used := r.validUpTo + n
    let tail := scan .empty (bytes.drop used)
    0 < n ∧ n ≤ 3 ∧ used ≤ bytes.length ∧
      s = ⟨r.text ++ replacement :: tail.text, tail.pending⟩
  | .incomplete => r.validUpTo < bytes.length ∧ bytes.length - r.validUpTo ≤ 3 ∧
      s.text = r.text ∧ s.pending.raw = bytes.drop r.validUpTo

private theorem prepend_correct (bytes : Bytes) (n v : Nat) (r : Validation)
    (fits : n ≤ bytes.length) (head : scan .empty bytes = emit v (scan .empty (bytes.drop n)))
    (tail : Correct (bytes.drop n) r) : Correct bytes (r.prepend n v) := by
  obtain ⟨used, text, stop⟩ := r
  cases stop <;> simp only [Correct, Validation.prepend, List.length_drop, List.drop_drop] at tail ⊢
  · exact ⟨by omega, by rw [head, tail.2]; rfl⟩
  · obtain ⟨pos, bound, len, eq⟩ := tail
    refine ⟨pos, bound, by omega, ?_⟩
    rw [head, eq, Nat.add_assoc]
    rfl
  · obtain ⟨pos, bound, txt, raw⟩ := tail
    rw [head]
    exact ⟨by omega, by omega, congrArg (v :: ·) txt, raw⟩

theorem validate_correct (bytes : Bytes) : Correct bytes (validate bytes) := by
  rw [validate.eq_def]
  cases bytes with
  | nil => exact ⟨rfl, rfl⟩
  | cons a rest =>
    have ok := probe_correct a rest
    simp only
    split
    · rename_i n h
      rw [h, Agrees] at ok
      simpa [Correct, emit] using
        And.intro ok.1 (And.intro ok.2.2.1 (And.intro ok.2.1 ok.2.2.2))
    · rename_i h
      rw [h, Agrees] at ok
      simpa [Correct] using ok
    · rename_i n v h
      rw [h, Agrees] at ok
      exact prepend_correct _ _ _ _ ok.2.1 ok.2.2.2 (validate_correct _)
termination_by bytes.length
decreasing_by apply shorter; assumption

end HoiminOracle.BaselineOutput.Utf8
