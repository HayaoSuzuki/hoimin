namespace HoiminOracle.ReduceOwnedWriteBudget

/-- The fast path charges the entire payload. A new observation can replace the old
upper bound when the destination has been truncated or removed. -/
def admit (limit upper payload : Nat) (fresh : Option Nat) : Option Nat :=
  if upper + payload < limit then some (upper + payload)
  else fresh.bind fun measured =>
    if measured + payload < limit then some (measured + payload) else none

theorem successful_write_preserves_upper_bound (limit upper afterReclaim payload written next : Nat)
    (reclaim : afterReclaim ≤ upper) (bounded : written ≤ payload)
    (accepted : admit limit upper payload (some afterReclaim) = some next) :
    afterReclaim + written ≤ next ∧ next < limit := by
  by_cases fast : upper + payload < limit
  · simp [admit, fast] at accepted
    omega
  · by_cases fresh : afterReclaim + payload < limit
    · simp [admit, fast, fresh] at accepted
      omega
    · simp [admit, fast, fresh] at accepted

theorem fresh_measurement_required_at_stale_limit (limit upper payload : Nat)
    (full : limit ≤ upper + payload) : admit limit upper payload none = none := by
  simp [admit, Nat.not_lt.mpr full]

theorem exact_limit_refused (upper afterReclaim payload : Nat) (bound : afterReclaim ≤ upper) :
    admit (afterReclaim + payload) upper payload (some afterReclaim) = none := by
  have full : ¬ upper + payload < afterReclaim + payload := by omega
  simp [admit, full]

example : admit 100 90 20 (some 60) = some 80 := by decide
example : admit 100 60 50 (some 60) ≠ some 110 := by decide
example : admit (2^64 - 1) (2^64 - 2) 10 (some (2^64 - 2)) = none := by decide

end HoiminOracle.ReduceOwnedWriteBudget
