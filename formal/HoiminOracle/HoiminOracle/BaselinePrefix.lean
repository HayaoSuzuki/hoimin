import HoiminOracle.BaselineValidate

namespace HoiminOracle.BaselineOutput.Utf8

-- Once the probe succeeds, any bytes beyond its width are irrelevant.
private theorem follow_stable (rest extra : Bytes) (seen payload left : Nat)
    (accept : Nat → Bool) (n v : Nat)
    (ok : follow seen payload left accept rest = .scalar n v) :
    seen < n ∧
    follow seen payload left accept (rest.take (n - seen) ++ extra) = .scalar n v := by
  induction rest generalizing seen payload left accept with
  | nil => simp [follow] at ok
  | cons b rest ih =>
    rw [follow] at ok
    split at ok
    · rename_i yes
      split at ok
      · rename_i last
        obtain ⟨rfl, rfl⟩ := Probe.scalar.inj ok
        simp [follow, yes, last]
      · rename_i more
        obtain ⟨pos, eq⟩ := ih _ _ _ _ ok
        refine ⟨by omega, ?_⟩
        rw [show n - seen = n - (seen + 1) + 1 by omega, List.take_succ_cons,
          List.cons_append, follow, ite_eq_left yes, ite_eq_right more]
        exact eq
    · contradiction

private theorem probe_stable (a : Nat) (rest extra : Bytes) (n v : Nat)
    (ok : probe a rest = .scalar n v) :
    probe a (rest.take (n - 1) ++ extra) = .scalar n v := by
  unfold probe at *
  split
  · rw [ite_eq_left (by assumption)] at ok
    exact ok
  all_goals rw [ite_eq_right (by assumption)] at ok
  split
  · rw [ite_eq_left (by assumption)] at ok
    exact (follow_stable _ _ _ _ _ _ _ _ ok).2
  rw [ite_eq_right (by assumption)] at ok
  split
  · rw [ite_eq_left (by assumption)] at ok
    exact (follow_stable _ _ _ _ _ _ _ _ ok).2
  rw [ite_eq_right (by assumption)] at ok
  split
  · rw [ite_eq_left (by assumption)] at ok
    exact (follow_stable _ _ _ _ _ _ _ _ ok).2
  rw [ite_eq_right (by assumption)] at ok
  contradiction

private theorem first_scalar (a n v : Nat) (rest extra : Bytes) (h : probe a rest = .scalar n v) :
    validate (((a :: rest).take n) ++ extra) = (validate extra).prepend n v := by
  have bounds := probe_correct a rest
  rw [h, Agrees] at bounds
  have stable := probe_stable a rest extra n v h
  have drop : (((a :: rest).take n) ++ extra).drop n = extra := by
    exact List.drop_left' (by rw [List.length_take, Nat.min_eq_left bounds.2.1])
  have eq : (a :: rest).take n = a :: rest.take (n - 1) := by
    cases n with
    | zero => omega
    | succ => rfl
  rw [eq, List.cons_append] at drop ⊢
  rw [validate.eq_def]
  simp only
  split
  · grind
  · grind
  · rename_i k w got
    obtain ⟨rfl, rfl⟩ := Probe.scalar.inj (got.symm.trans stable)
    rw [drop]

-- Replacing everything after valid_up_to preserves the first run,
-- including its scalar values even when the replacement is empty.
theorem validate_take_append (bytes extra : Bytes) :
    let r := validate bytes
    let t := validate extra
    validate (bytes.take r.validUpTo ++ extra) =
      ⟨r.validUpTo + t.validUpTo, r.text ++ t.text, t.stop⟩ := by
  rw [validate.eq_def bytes]
  cases bytes with
  | nil => simp
  | cons a rest =>
    simp only
    split
    · simp
    · simp
    · rename_i n v h
      simp only [Validation.prepend, List.take_add, List.append_assoc]
      rw [first_scalar _ _ _ _ _ h, validate_take_append ((a :: rest).drop n) extra]
      simp [Validation.prepend, Nat.add_assoc]
termination_by bytes.length
decreasing_by apply shorter; assumption

theorem revalidate (bytes : Bytes) :
    let r := validate bytes
    validate (bytes.take r.validUpTo) = ⟨r.validUpTo, r.text, .complete⟩ := by
  have endOfInput : validate [] = ⟨0, [], .complete⟩ := by rw [validate.eq_def]
  simpa only [List.append_nil, endOfInput, Nat.add_zero] using validate_take_append bytes []

theorem longest (first extra : Bytes) (ok : (validate first).stop = .complete) :
    first.length ≤ (validate (first ++ extra)).validUpTo := by
  have good := validate_correct first
  simp only [Correct, ok] at good
  have eq := validate_take_append first extra
  simp only [good.1, List.take_length] at eq
  rw [eq]
  exact Nat.le_add_right _ _

end HoiminOracle.BaselineOutput.Utf8
