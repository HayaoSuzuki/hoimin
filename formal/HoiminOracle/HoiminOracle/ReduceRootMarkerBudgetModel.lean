import HoiminOracle.ReduceCopyReserveModel

namespace HoiminOracle.ReduceRootMarkerBudget

structure Sample where
  owned : Nat
  limit : Nat
  available : Nat
  reserve : Nat

def payload (jsonBytes : Nat) : Nat := jsonBytes + 1

def admits (sample : Option Sample) (jsonBytes : Nat) : Bool :=
  match sample with
  | none => false
  | some s =>
    let total := 2 * payload jsonBytes
    decide (s.owned + total < s.limit) &&
      ReduceCopyReserve.permits s.reserve s.available total

theorem admitted_prefix_fits (s : Sample) (jsonBytes written : Nat)
    (admitted : admits (some s) jsonBytes = true)
    (prefixBound : written ≤ 2 * payload jsonBytes) :
    s.owned + written < s.limit ∧ s.reserve < s.available - written := by
  simp [admits, ReduceCopyReserve.permits] at admitted
  omega

theorem exact_owned_limit_refused (owned available reserve jsonBytes : Nat) :
    admits (some ⟨owned, owned + 2 * payload jsonBytes, available, reserve⟩) jsonBytes = false := by
  simp [admits]

theorem exact_reserve_refused (owned limit reserve jsonBytes : Nat) :
    admits (some ⟨owned, limit, reserve + 2 * payload jsonBytes, reserve⟩) jsonBytes = false := by
  simp [admits, ReduceCopyReserve.permits]

theorem missing_measurement_refused (jsonBytes : Nat) : admits none jsonBytes = false := rfl

example : admits (some ⟨7, 30, 123, 100⟩) 10 = true := by decide
example : admits (some ⟨7, 29, 123, 100⟩) 10 = false := by decide

end HoiminOracle.ReduceRootMarkerBudget
