import HoiminOracle.ReduceRootMarkerBudgetModel

namespace HoiminOracle.ShellRootMarkerBudget

def pair (jsonBytes : Nat) : Nat := 2 * ReduceRootMarkerBudget.payload jsonBytes

def admits (execution delivery limit free reserve : Nat) : Bool :=
  let total := pair execution + pair delivery
  decide (total < limit ∧ reserve + total < free)

theorem both_pairs_reserved_before_first_write (execution delivery limit free reserve written : Nat)
    (admitted : admits execution delivery limit free reserve = true)
    (bounded : written ≤ pair execution + pair delivery) :
    written < limit ∧ reserve < free - written := by
  simp [admits] at admitted
  omega

theorem execution_headroom_alone_does_not_allow_start
    (execution delivery free reserve : Nat) :
    admits execution delivery (pair execution + pair delivery) free reserve = false := by
  simp [admits]

theorem exact_reserve_refuses_both (execution delivery limit reserve : Nat) :
    admits execution delivery limit (reserve + (pair execution + pair delivery)) reserve = false := by
  simp [admits]

end HoiminOracle.ShellRootMarkerBudget
