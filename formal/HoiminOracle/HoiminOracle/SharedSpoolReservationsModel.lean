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

inductive Abandonment where
  | unused | writeMayBeInFlight

structure Accounting where
  upperOwned : Nat
  pendingOwned : Nat
  pendingOnDestination : Nat

def reconcileAbandonment (state : Accounting) (owned filesystem : Nat)
    (sameDestination : Bool) : Abandonment → Accounting
  | .writeMayBeInFlight => state
  | .unused =>
      ⟨state.upperOwned - owned, state.pendingOwned - owned,
        if sameDestination then state.pendingOnDestination - filesystem
        else state.pendingOnDestination⟩

theorem releasing_unused_charge_preserves_cached_committed_bytes (state : Accounting)
    (owned filesystem : Nat) (sameDestination : Bool)
    (tracked : owned ≤ state.pendingOwned) (upperBound : state.pendingOwned ≤ state.upperOwned) :
    let reconciled := reconcileAbandonment state owned filesystem sameDestination .unused
    reconciled.upperOwned - reconciled.pendingOwned = state.upperOwned - state.pendingOwned ∧
      reconciled.pendingOwned + owned = state.pendingOwned := by
  simp only [reconcileAbandonment]
  omega

theorem unused_filesystem_charge_is_released_only_on_its_destination (state : Accounting)
    (owned filesystem : Nat) :
    (reconcileAbandonment state owned filesystem true .unused).pendingOnDestination =
        state.pendingOnDestination - filesystem ∧
      (reconcileAbandonment state owned filesystem false .unused).pendingOnDestination =
        state.pendingOnDestination := ⟨rfl, rfl⟩

theorem in_flight_abandonment_cannot_credit_any_capacity (state : Accounting)
    (owned filesystem : Nat) (sameDestination : Bool) :
    reconcileAbandonment state owned filesystem sameDestination .writeMayBeInFlight = state := rfl

structure ReservationCharge where
  destination : Nat
  owned : Nat
  filesystem : Nat

def queuedOwned : List ReservationCharge → Nat
  | [] => 0
  | charge :: rest => charge.owned + queuedOwned rest

def queuedOn (destination : Nat) : List ReservationCharge → Nat
  | [] => 0
  | charge :: rest =>
      (if charge.destination = destination then charge.filesystem else 0) +
        queuedOn destination rest

def reconcileQueue (destination : Nat) (state : Accounting) :
    List ReservationCharge → Accounting
  | [] => state
  | charge :: rest =>
      reconcileQueue destination
        (reconcileAbandonment state charge.owned charge.filesystem
          (decide (charge.destination = destination)) .unused) rest

theorem reconcile_queue_subtracts_its_total (destination : Nat) (state : Accounting)
    (queue : List ReservationCharge) :
    reconcileQueue destination state queue =
      ⟨state.upperOwned - queuedOwned queue, state.pendingOwned - queuedOwned queue,
        state.pendingOnDestination - queuedOn destination queue⟩ := by
  induction queue generalizing state with
  | nil => simp [reconcileQueue, queuedOwned, queuedOn]
  | cons charge rest ih =>
      rw [reconcileQueue, ih]
      by_cases same : charge.destination = destination <;>
        simp [reconcileAbandonment, queuedOwned, queuedOn, same, Nat.sub_sub]

theorem reconciling_unused_preserves_every_remaining_charge (destination : Nat)
    (committed : Nat) (remaining queue : List ReservationCharge) :
    reconcileQueue destination
      ⟨committed + queuedOwned remaining + queuedOwned queue,
        queuedOwned remaining + queuedOwned queue,
        queuedOn destination remaining + queuedOn destination queue⟩ queue =
      ⟨committed + queuedOwned remaining, queuedOwned remaining,
        queuedOn destination remaining⟩ := by
  rw [reconcile_queue_subtracts_its_total]
  simp

example : reserveOwned 100 40 35 35 = false := by decide
example : reserveOwned 100 40 0 35 = true := by decide
example : reserveFilesystem 80 10 35 35 = false := by decide
example : reserveFilesystem 50 10 0 35 = true := by decide

end HoiminOracle.SharedSpoolReservations
