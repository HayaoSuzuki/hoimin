namespace HoiminOracle.SharedSpoolReservations

def reserveOwned (limit visible pending requested : Nat) : Bool :=
  decide (visible + pending + requested < limit)

def reserveFilesystem (available floor pendingOnDestination requested : Nat) : Bool :=
  decide (floor + pendingOnDestination + requested < available)

theorem pending_growth_cannot_exceed_owned_limit
    (limit visible pending requested written : Nat)
    (allowed : reserveOwned limit visible pending requested = true)
    (remaining : written ≤ pending) :
    visible + written + requested < limit := by
  simp [reserveOwned] at allowed
  omega

theorem pending_growth_preserves_free_space
    (available floor pendingOnDestination requested written : Nat)
    (allowed : reserveFilesystem available floor pendingOnDestination requested = true)
    (remaining : written ≤ pendingOnDestination) :
    floor < available - written - requested := by
  simp [reserveFilesystem] at allowed
  omega

inductive Completion where
  | flushed | unconfirmed

def release (pending bytes : Nat) : Completion → Nat
  | .flushed => pending - bytes
  | .unconfirmed => pending

theorem transferring_flushed_bytes_to_sample_preserves_total
    (visible pending bytes : Nat) (tracked : bytes ≤ pending) :
    (visible + bytes) + release pending bytes .flushed = visible + pending := by
  simp only [release]
  omega

theorem abandoning_write_keeps_pending (pending bytes : Nat) :
    release pending bytes .unconfirmed = pending := rfl

example : reserveOwned 100 40 35 35 = false := by decide
example : reserveOwned 100 40 0 35 = true := by decide
example : reserveFilesystem 80 10 35 35 = false := by decide
example : reserveFilesystem 50 10 0 35 = true := by decide

end HoiminOracle.SharedSpoolReservations
