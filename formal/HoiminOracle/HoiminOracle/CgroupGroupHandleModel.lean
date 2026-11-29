namespace HoiminOracle.CgroupGroupHandle

inductive Identity | original | replacement
  deriving DecidableEq

inductive Reply | delivered | gone | unsupported | denied
  deriving DecidableEq

def groupTarget (handle : Option Identity) (member authorized : Bool) : Option Identity :=
  if member && authorized then handle else none

def groupFailure (target : Option Identity) (reply : Reply) : Bool :=
  target.isSome && decide (reply = .denied)

theorem sends_only_to_the_original_descriptor (member authorized : Bool)
    (target : Identity) (allowed : groupTarget (some .original) member authorized = some target) :
    target = .original ∧ member = true ∧ authorized = true := by
  cases member <;> cases authorized <;> simp_all [groupTarget, eq_comm]

theorem missing_descriptor_produces_no_group_failure (member authorized : Bool) (reply : Reply) :
    groupTarget none member authorized = none ∧
    groupFailure (groupTarget none member authorized) reply = false := by
  cases member <;> cases authorized <;> simp [groupTarget, groupFailure]

theorem unsupported_group_signal_produces_no_group_failure (target : Option Identity) :
    groupFailure target .unsupported = false := by
  cases target <;> simp [groupFailure]

theorem a_denied_group_signal_records_a_group_failure (target : Identity) :
    groupFailure (some target) .denied = true := rfl

end HoiminOracle.CgroupGroupHandle
