import Std

namespace HoiminOracle.CleanupReadyCapacity

def provision (limit markers slot : Nat) : Bool := decide (markers + slot < limit)

theorem serialized_slot_within_projection (limit markers bound actual : Nat)
    (admitted : provision limit markers bound = true) (bounded : actual ≤ bound) :
    markers + actual < limit := by
  simp [provision] at admitted
  omega

def authorize (quiescent sameSlot matchingLease : Bool) : Bool :=
  quiescent && sameSlot && matchingLease

theorem authorization_requires_identity_and_quiescence (quiescent sameSlot matchingLease : Bool)
    (ready : authorize quiescent sameSlot matchingLease = true) :
    quiescent = true ∧ sameSlot = true ∧ matchingLease = true := by
  simpa [authorize, Bool.and_eq_true, and_assoc] using ready

/-- The checked flag offset is inside the existing file, so overwriting one byte never extends it. -/
theorem flag_update_preserves_extent (slotBytes offset : Nat) (inside : offset < slotBytes) :
    max slotBytes (offset + 1) = slotBytes := by
  omega

end HoiminOracle.CleanupReadyCapacity
