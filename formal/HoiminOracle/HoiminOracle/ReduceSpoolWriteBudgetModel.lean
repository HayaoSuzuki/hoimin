import HoiminOracle.ReduceOwnedWriteBudgetModel
import HoiminOracle.ReduceCopyReserveModel

namespace HoiminOracle.ReduceSpoolWriteBudget

/-- Only the part that fits beyond the already-written extent grows the file. -/
def growth (capacity retained chunk : Nat) : Nat := min chunk (capacity - retained)

theorem projected_extent (capacity retained chunk : Nat) (initial : retained ≤ capacity) :
    retained + growth capacity retained chunk = min capacity (retained + chunk) := by
  simp only [growth]
  omega

theorem full_ring_does_not_grow (capacity chunk : Nat) : growth capacity capacity chunk = 0 := by
  simp [growth]

theorem admitted_growth_preserves_both_limits
    (capacity retained chunk limit upper measured next reserve available : Nat)
    (bounded : measured ≤ upper)
    (owned : ReduceOwnedWriteBudget.admit limit upper (growth capacity retained chunk)
      (some measured) = some next)
    (free : ReduceCopyReserve.permits reserve available (growth capacity retained chunk) = true) :
    measured + growth capacity retained chunk < limit ∧
      reserve < available - growth capacity retained chunk := by
  have ownedFits := ReduceOwnedWriteBudget.successful_write_preserves_upper_bound
    limit upper measured (growth capacity retained chunk) (growth capacity retained chunk) next
    bounded (Nat.le_refl _) owned
  simp [ReduceCopyReserve.permits] at free
  omega

end HoiminOracle.ReduceSpoolWriteBudget
