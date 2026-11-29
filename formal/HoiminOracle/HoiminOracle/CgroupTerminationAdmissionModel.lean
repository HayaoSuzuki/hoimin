namespace HoiminOracle.CgroupTerminationAdmission

inductive MemberReply where
  | delivered | gone | denied
  deriving DecidableEq

inductive Route where
  | subtree | descriptor
  deriving DecidableEq

structure Evidence where
  migrated : Bool
  kernelOk : Bool
  descriptor : Bool
  member : MemberReply
  cleanupOk : Bool

def selectedRoute (evidence : Evidence) : Option Route :=
  if !evidence.migrated then none
  else if evidence.kernelOk then some .subtree
  else if evidence.descriptor && decide (evidence.member = .delivered) then some .descriptor
  else none

inductive Outcome where
  | available (route : Route) | unavailable | cleanupPending
  deriving DecidableEq

def classify (evidence : Evidence) : Outcome :=
  if !evidence.cleanupOk then .cleanupPending
  else match selectedRoute evidence with
    | some route => .available route
    | none => .unavailable

theorem subtree_route_precedes_descriptor (descriptor cleanup : Bool) (member : MemberReply) :
    selectedRoute ⟨true, true, descriptor, member, cleanup⟩ = some .subtree := rfl

theorem missing_route_cannot_be_replaced_by_cleanup_success (descriptor : Bool)
    (member : MemberReply) (unavailable : descriptor = false ∨ member ≠ .delivered) :
    classify ⟨true, false, descriptor, member, true⟩ = .unavailable := by
  rcases unavailable with absent | failed
  · simp [classify, selectedRoute, absent]
  · simp [classify, selectedRoute, failed]

theorem lost_probe_is_not_descriptor_evidence (cleanup : Bool) :
    selectedRoute ⟨true, false, true, .gone, cleanup⟩ = none := rfl

theorem migration_failure_cannot_admit (kernel descriptor cleanup : Bool) (member : MemberReply) :
    selectedRoute ⟨false, kernel, descriptor, member, cleanup⟩ = none := rfl

theorem available_requires_verified_route (evidence : Evidence) (route : Route)
    (available : classify evidence = .available route) :
    evidence.cleanupOk = true ∧ selectedRoute evidence = some route := by
  cases cleanup : evidence.cleanupOk <;> cases found : selectedRoute evidence <;>
    simp_all [classify]

theorem pending_cleanup_prevents_admission (evidence : Evidence) (pending : evidence.cleanupOk = false) :
    classify evidence = .cleanupPending := by
  simp [classify, pending]

example : classify ⟨true, false, false, .denied, true⟩ ≠ .available .subtree := by decide

end HoiminOracle.CgroupTerminationAdmission
