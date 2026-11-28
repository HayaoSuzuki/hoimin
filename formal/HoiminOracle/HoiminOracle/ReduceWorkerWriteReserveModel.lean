import HoiminOracle.ReduceCopyReserveModel

namespace HoiminOracle.ReduceWorkerWriteReserve

structure Trial where
  written : Bool
  launched : Bool
  status : Nat
  deriving DecidableEq

/-- Space is sampled after the destination is truncated and before its new payload.
Dispatch applies the complete run policy to the prepared worker. -/
def trial (reserve bytes : Nat) (freeAtWrite : Option Nat) (dispatchFits : Bool) : Trial :=
  match freeAtWrite with
  | none => ⟨false, false, 3⟩
  | some free =>
      if ReduceCopyReserve.permits reserve free bytes then
        ⟨true, dispatchFits, if dispatchFits then 0 else 4⟩
      else ⟨false, false, 4⟩

theorem write_requires_projected_space (reserve bytes : Nat) (free : Option Nat) (dispatchFits : Bool) :
    (trial reserve bytes free dispatchFits).written = true ↔
      ∃ available, free = some available ∧ reserve + bytes < available := by
  cases free with
  | none => simp [trial]
  | some available =>
    by_cases fits : reserve + bytes < available <;>
      simp [trial, ReduceCopyReserve.permits, fits]

theorem no_launch_without_final_admission (reserve bytes : Nat) (free : Option Nat) :
    (trial reserve bytes free false).launched = false := by
  cases free with
  | none => rfl
  | some available => simp [trial]; split <;> rfl

theorem exact_reserve_blocks_payload (reserve bytes : Nat) (dispatchFits : Bool) :
    trial reserve bytes (some (reserve + bytes)) dispatchFits = ⟨false, false, 4⟩ := by
  simp [trial, ReduceCopyReserve.permits]

example : trial 100 15 (some 115) true ≠ ⟨true, true, 0⟩ := by decide
example : trial 100 15 (some 110) true ≠ trial 100 15 (some 116) true := by decide
example : trial 100 15 none true = ⟨false, false, 3⟩ := by decide

end HoiminOracle.ReduceWorkerWriteReserve
