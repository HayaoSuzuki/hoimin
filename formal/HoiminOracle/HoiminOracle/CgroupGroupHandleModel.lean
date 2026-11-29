namespace HoiminOracle.CgroupGroupHandle

inductive Identity | original | replacement
  deriving DecidableEq

inductive Reply | delivered | gone | unsupported | denied
  deriving DecidableEq

def groupTarget (handle : Option Identity) (member authorized : Bool) : Option Identity :=
  if member && authorized then handle else none

def scansMembers (target : Option Identity) (reply : Reply) : Bool :=
  !(target.isSome && decide (reply = .denied))

theorem sends_only_to_the_original_descriptor (member authorized : Bool)
    (target : Identity) (allowed : groupTarget (some .original) member authorized = some target) :
    target = .original ∧ member = true ∧ authorized = true := by
  cases member <;> cases authorized <;> simp_all [groupTarget, eq_comm]

theorem missing_descriptor_requires_membership_cleanup (member authorized : Bool) (reply : Reply) :
    groupTarget none member authorized = none ∧
    scansMembers (groupTarget none member authorized) reply = true := by
  cases member <;> cases authorized <;> simp [groupTarget, scansMembers]

theorem unavailable_group_signal_keeps_member_scan (target : Option Identity) :
    scansMembers target .unsupported = true := by
  cases target <;> simp [scansMembers]

theorem a_denied_group_signal_preserves_the_error_precedence (target : Identity) :
    scansMembers (some target) .denied = false := rfl

end HoiminOracle.CgroupGroupHandle
