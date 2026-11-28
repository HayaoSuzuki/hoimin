import HoiminOracle.ReducePreparationCapacityModel
import HoiminOracle.SharedSpoolReservationsModel

namespace HoiminOracle.ShellWorkspaceCopyCapacity

open HoiminOracle.SharedSpoolReservations

structure Usage where
  execution : Nat
  delivery : Nat
  pending : Nat

def Usage.committed (usage : Usage) : Nat := usage.execution + usage.delivery

def preflightFits (limit bytes workers : Nat) (usage : Usage) : Bool :=
  ReducePreparationCapacity.snapshotFits limit (usage.committed + usage.pending) bytes workers

def workerFits (limit bytes : Nat) (usage : Usage) : Bool :=
  reserveOwned limit usage.committed usage.pending bytes

/-- After synchronous materialization returns, a scan observes the retained prefix.
The claim covers the complete copy until then, even if the scan sees some of it. -/
def settle (usage : Usage) (claimed retained : Nat) : Usage :=
  { usage with execution := usage.execution + retained, pending := usage.pending - claimed }

theorem planned_snapshot_prefix_fits (limit bytes workers copied : Nat) (usage : Usage)
    (accepted : preflightFits limit bytes workers usage = true) (prefixFits : copied ≤ bytes) :
    usage.execution + usage.delivery + usage.pending + copied * (workers + 1) < limit := by
  have prefixAccepted := ReducePreparationCapacity.every_snapshot_prefix_fits
    limit (usage.committed + usage.pending) bytes copied workers accepted prefixFits
  simpa [ReducePreparationCapacity.snapshotFits, Usage.committed] using prefixAccepted

theorem in_flight_copy_cannot_overcommit (limit bytes visibleBefore : Nat) (usage : Usage)
    (accepted : workerFits limit bytes usage = true) (prefixFits : visibleBefore ≤ usage.pending) :
    usage.execution + usage.delivery + visibleBefore + bytes < limit := by
  exact pending_growth_cannot_exceed_owned_limit limit usage.committed usage.pending bytes
    visibleBefore accepted prefixFits

theorem settling_copy_preserves_capacity (usage : Usage) (claimed retained : Nat)
    (tracked : claimed ≤ usage.pending) (prefixFits : retained ≤ claimed) :
    (settle usage claimed retained).committed + (settle usage claimed retained).pending ≤
      usage.committed + usage.pending := by
  simp only [settle, Usage.committed]
  omega

example : preflightFits 100 20 2 ⟨10, 30, 0⟩ = false := by decide
example : workerFits 100 20 ⟨30, 35, 0⟩ = true := by decide
example : workerFits 100 20 ⟨30, 35, 20⟩ = false := by decide
example : workerFits 100 0 (settle ⟨40, 30, 0⟩ 0 0) = true := by decide

end HoiminOracle.ShellWorkspaceCopyCapacity
