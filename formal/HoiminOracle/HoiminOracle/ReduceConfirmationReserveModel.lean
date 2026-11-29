namespace HoiminOracle.ReduceConfirmationReserve

structure Samples where
  first : Nat
  second : Nat
  third : Nat

def Samples.peak (samples : Samples) : Nat :=
  max samples.first (max samples.second samples.third)

def reserve (original reduced : Samples) : Nat :=
  let paired := 3 * (original.peak + reduced.peak)
  paired + paired / 5

def admits (original reduced : Samples) (remaining : Nat) : Bool :=
  decide (reserve original reduced < remaining)

theorem exact_reserve_rejects (original reduced : Samples) :
    admits original reduced (reserve original reduced) = false := by
  simp [admits]

theorem one_tick_above_reserve_admits (original reduced : Samples) :
    admits original reduced (reserve original reduced + 1) = true := by
  simp [admits]

def maxDurationNanos : Nat := 2 ^ 64 * 1000000000 - 1
def maxU128 : Nat := 2 ^ 128 - 1

/-- Three maximum-length pairs plus their margin fit in u128 nanoseconds. -/
theorem duration_samples_fit (original reduced : Samples)
    (o : original.peak ≤ maxDurationNanos) (r : reduced.peak ≤ maxDurationNanos) :
    reserve original reduced ≤ maxU128 := by
  simp only [reserve, maxDurationNanos, maxU128] at *
  omega

private def year : Nat := 31536000000000000
private def original : Samples := ⟨100 * year, 90 * year, 99 * year⟩
private def reduced : Samples := ⟨96 * year, 95 * year, 96 * year⟩
private def narrowed (original reduced : Samples) (remaining : Nat) : Bool :=
  decide (min (2 ^ 64 - 1) (reserve original reduced) < remaining)

example : admits original reduced (700 * year) = false := by decide
example : narrowed original reduced (700 * year) = true := by decide

end HoiminOracle.ReduceConfirmationReserve
