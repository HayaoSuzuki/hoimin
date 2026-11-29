import HoiminOracle.ReduceDispatchDiskModel

namespace HoiminOracle.ReduceCopyReserve

/-- Logical bytes reserved against the filesystem reading acquired at this copy stage. -/
def permits (reserve available bytes : Nat) : Bool := decide (reserve + bytes < available)

structure Preparation where
  snapshot : Bool
  worker : Bool

def prepare (reserve estimate actual snapshotFree workerFree : Nat) : Preparation :=
  let snapshot := permits reserve snapshotFree estimate && permits reserve snapshotFree actual
  { snapshot, worker := snapshot && permits reserve workerFree actual }

theorem projected_space_matches_live_policy (limit owned reserve available bytes : Nat)
    (ownedFits : owned < limit) :
    permits reserve available bytes = true ↔
      ReduceDispatchDisk.permits ⟨limit, reserve⟩ (some ⟨owned, available - bytes⟩) = true := by
  rw [ReduceDispatchDisk.sample_permits_iff]
  simp [permits, ownedFits] <;> omega

theorem projection_at_reserve_rejected (reserve bytes : Nat) :
    permits reserve (reserve + bytes) bytes = false := by
  simp [permits]

theorem admitted_snapshot_respects_size_growth (reserve estimate actual snapshotFree workerFree : Nat)
    (copy : (prepare reserve estimate actual snapshotFree workerFree).snapshot = true) :
    reserve + estimate < snapshotFree ∧ reserve + actual < snapshotFree := by
  simpa [prepare, permits] using copy

theorem worker_requires_its_own_measurement (reserve estimate actual snapshotFree workerFree : Nat)
    (copy : (prepare reserve estimate actual snapshotFree workerFree).worker = true) :
    reserve + actual < workerFree := by
  simp [prepare, permits, Bool.and_eq_true] at copy
  exact copy.2

example : (prepare 100 10 10 121 110).worker = false := by decide
example : (prepare 100 10 10 121 121).worker = true := by decide

end HoiminOracle.ReduceCopyReserve
