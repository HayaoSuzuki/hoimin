import HoiminOracle.SharedSpoolReservationsModel

namespace HoiminOracle.ShellWorkerWriteCapacity

open HoiminOracle.SharedSpoolReservations

structure Usage where
  limit : Nat
  visible : Nat
  pending : Nat
  available : Nat
  floor : Nat
  pendingOnDestination : Nat

/-- The sample follows truncation. A logical meter may count each link,
while a rewrite of the same file uses space on the destination once. -/
def admits (usage : Usage) (payload links : Nat) : Bool :=
  reserveOwned usage.limit usage.visible usage.pending (payload * links) &&
    reserveFilesystem usage.available usage.floor usage.pendingOnDestination payload

theorem pending_writers_and_link_counts_respect_both_limits
    (usage : Usage) (payload links : Nat) (allowed : admits usage payload links = true) :
    usage.visible + usage.pending + payload * links < usage.limit ∧
      usage.floor + usage.pendingOnDestination + payload < usage.available := by
  simpa [admits, reserveOwned, reserveFilesystem] using allowed

theorem settling_failed_prefix_never_increases_reserved_usage
    (visible pending reserved retained links : Nat)
    (tracked : reserved * links ≤ pending) (prefixFits : retained ≤ reserved) :
    visible + retained * links + (pending - reserved * links) ≤ visible + pending := by
  have bound := Nat.mul_le_mul_right links prefixFits
  omega

theorem snapshot_restore_at_owned_limit_is_refused (usage : Usage) (payload links : Nat)
    (boundary : usage.visible + usage.pending + payload * links = usage.limit) :
    admits usage payload links = false := by
  simp [admits, reserveOwned, boundary]

example : admits ⟨100, 60, 0, 100, 1, 0⟩ 35 1 = true := by decide
example : admits ⟨100, 40, 35, 100, 1, 35⟩ 30 1 = false := by decide
example : admits ⟨100, 10, 0, 51, 20, 0⟩ 30 2 = true := by decide

end HoiminOracle.ShellWorkerWriteCapacity
