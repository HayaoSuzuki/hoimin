import HoiminOracle.DiskGuardModel

namespace HoiminOracle.ReduceDispatchDisk

structure Limits where
  maxOwned : Nat
  minFree : Nat

structure Reading where
  owned : Nat
  free : Nat

def permits (limits : Limits) (sample : Option Reading) : Bool :=
  sample.any fun reading =>
    (DiskGuard.observationReasons reading.owned limits.maxOwned reading.free limits.minFree).isEmpty

/-- Worker preparation separates the first sample from the sample used for launch. -/
def dispatch (limits : Limits) (initial prepared : Option Reading) : Bool :=
  permits limits initial && permits limits prepared

theorem sample_permits_iff (limits : Limits) (reading : Reading) :
    permits limits (some reading) = true ↔
      reading.owned < limits.maxOwned ∧ limits.minFree < reading.free := by
  by_cases reserve : reading.free ≤ limits.minFree <;>
    by_cases size : limits.maxOwned ≤ reading.owned <;>
    simp [permits, DiskGuard.observationReasons, reserve, size] <;> omega

theorem dispatch_requires_both_samples (limits : Limits) (initial prepared : Reading) :
    dispatch limits (some initial) (some prepared) = true ↔
      (initial.owned < limits.maxOwned ∧ limits.minFree < initial.free) ∧
      (prepared.owned < limits.maxOwned ∧ limits.minFree < prepared.free) := by
  simp [dispatch, sample_permits_iff]

theorem no_dispatch_without_post_preparation_sample (limits : Limits) (initial : Option Reading) :
    dispatch limits initial none = false := by
  simp [dispatch, permits]

private def limits : Limits := ⟨4096, 1⟩
private def initial : Reading := ⟨0, 8192⟩
private def grown : Reading := ⟨8192, 8192⟩

example : permits limits (some initial) = true := rfl
example : dispatch limits (some initial) (some grown) = false := rfl
example : dispatch limits (some initial) (some ⟨4096, 8192⟩) = false := rfl
example : dispatch limits (some initial) (some ⟨0, 1⟩) = false := rfl

end HoiminOracle.ReduceDispatchDisk
