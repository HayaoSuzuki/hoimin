import HoiminOracle.TopBudgetProjectionProofs

namespace HoiminOracle.TopBudgetProjection.Specification

-- Specify projection fields directly in nanoseconds over natural numbers.
-- Positive jobs keep the numerator nonnegative and the divisor nonzero.
-- Neither the numerator nor the product uses machine arithmetic.
def durationMaxNanos : Nat := (2^64 - 1) * 1000000000 + 999999999

def autoTimeoutNanos (baseline : Nat) : Nat :=
  max (min (2 * baseline + 1000000000) durationMaxNanos) 5000000000

def timeout (i : Input) : Nat :=
  match i.timeoutMode with
  | .auto => autoTimeoutNanos i.baseline
  | .fixed value => value

-- Keep the closed-form calculation independent of the oracle's implementation
-- of rounding and saturation. Rust tests compare these fields on the corpus.
def Satisfies (i : Input) (r : Projection) : Prop :=
  r.selected = i.selected ∧
  r.jobs = i.jobs ∧
  r.plannedTotalTimeout = i.plannedTotalTimeout ∧
  r.baseline = i.baseline ∧
  r.remaining = i.remaining ∧
  r.waves = (i.selected + i.jobs - 1) / i.jobs ∧
  r.effectiveMutantTimeout = timeout i ∧
  r.projectedCapacity = min (r.effectiveMutantTimeout * r.waves) durationMaxNanos ∧
  r.shortfall = decide (r.projectedCapacity > r.remaining)

theorem ceiling_eq_waves (n j : Nat) (positive : 0 < j) :
    (n + j - 1) / j = waves n j := by
  apply Nat.div_eq_of_lt_le
  · by_cases empty : n = 0
    · simp [empty, waves_zero]
    have lower := one_fewer_wave_does_not_cover n j positive (by omega)
    rw [Nat.sub_mul, Nat.one_mul] at lower
    omega
  · have upper := waves_cover n j positive
    rw [Nat.add_mul, Nat.one_mul]
    omega

theorem auto_eq (baseline : Nat) :
    autoTimeoutNanos baseline = autoTimeout durationMax ticksPerSecond baseline := by
  unfold autoTimeoutNanos durationMaxNanos autoTimeout saturatingAdd saturatingMul
    durationMax ticksPerSecond
  omega

theorem timeout_eq (i : Input) (maximum : i.durationMax = durationMax)
    (units : i.ticksPerSecond = ticksPerSecond) : timeout i = effectiveTimeout i := by
  unfold timeout effectiveTimeout
  cases i.timeoutMode <;> simp [maximum, units, auto_eq]

-- Every observed field, including the independent is_shortfall call, is
-- determined by the contract. Conversely the oracle satisfies all clauses.
theorem satisfies_iff (i : Input) (r : Projection) (positive : 0 < i.jobs)
    (maximum : i.durationMax = durationMax) (units : i.ticksPerSecond = ticksPerSecond) :
    Satisfies i r ↔ r = project i := by
  have cap : durationMaxNanos = i.durationMax := by rw [maximum]; decide
  simp only [Satisfies, ceiling_eq_waves _ _ positive, timeout_eq i maximum units, cap]
  constructor
  · cases r
    dsimp only
    rintro ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, warning⟩
    simpa [project, saturatingMul, Nat.min_comm] using warning
  · rintro rfl
    simp [project, saturatingMul, Nat.min_comm]

end HoiminOracle.TopBudgetProjection.Specification
