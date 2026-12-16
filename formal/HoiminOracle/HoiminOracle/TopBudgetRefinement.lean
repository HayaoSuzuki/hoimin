import HoiminOracle.TopBudgetProjectionProofs

namespace HoiminOracle.TopBudgetProjection.Creusot

-- Natural-number views of the production contracts in hoimin-budget-math.
-- Positive jobs keep the numerator nonnegative and the divisor nonzero.
-- Neither the numerator nor the product uses machine arithmetic.
def durationMaxNanos : Nat := (2^64 - 1) * 1000000000 + 999999999

def autoTimeoutNanos (baseline : Nat) : Nat :=
  max (min (2 * baseline + 1000000000) durationMaxNanos) 5000000000

def timeout (i : Input) : Nat :=
  match i.timeoutMode with
  | .auto => autoTimeoutNanos i.baseline
  | .fixed value => value

-- The audit checks the text of each translated clause against the same
-- manifest used by the production proof. The translation itself is reviewed.
structure Clause where
  source : String
  holds : Input → Projection → Prop

def projection : List Clause := [
  ⟨"ensures(result.selected == selected)", fun i r => r.selected = i.selected⟩,
  ⟨"ensures(result.jobs@ == jobs@)", fun i r => r.jobs = i.jobs⟩,
  ⟨"ensures(result.planned_total_timeout@ == planned_total_timeout@)",
    fun i r => r.plannedTotalTimeout = i.plannedTotalTimeout⟩,
  ⟨"ensures(result.baseline@ == baseline@)", fun i r => r.baseline = i.baseline⟩,
  ⟨"ensures(result.remaining@ == remaining@)", fun i r => r.remaining = i.remaining⟩,
  ⟨"ensures(result.waves@ == (selected@ + jobs@ - 1) / jobs@)",
    fun i r => r.waves = (i.selected + i.jobs - 1) / i.jobs⟩,
  ⟨"ensures(match mutant_timeout { MutantTimeout::Auto => " ++
    "result.effective_mutant_timeout@ == auto_timeout_nanos(baseline@), " ++
    "MutantTimeout::Fixed(value) => result.effective_mutant_timeout@ == value@, })",
    fun i r => r.effectiveMutantTimeout = timeout i⟩,
  ⟨"ensures(result.projected_capacity@ == " ++
    "(result.effective_mutant_timeout@ * result.waves@).min(duration_max_nanos()))",
    fun _ r => r.projectedCapacity = min (r.effectiveMutantTimeout * r.waves) durationMaxNanos⟩
]

def shortfall : Clause :=
  ⟨"ensures(result == (self.projected_capacity@ > self.remaining@))",
    fun _ r => r.shortfall = decide (r.projectedCapacity > r.remaining)⟩

def Satisfies (i : Input) (r : Projection) : Prop :=
  projection.foldr (fun c rest => c.holds i r ∧ rest) (shortfall.holds i r)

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
  simp only [Satisfies, projection, List.foldr_cons, List.foldr_nil, shortfall,
    ceiling_eq_waves _ _ positive, timeout_eq i maximum units, cap]
  constructor
  · cases r
    dsimp only
    rintro ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, warning⟩
    simpa [project, saturatingMul, Nat.min_comm] using warning
  · rintro rfl
    simp [project, saturatingMul, Nat.min_comm]

end HoiminOracle.TopBudgetProjection.Creusot
