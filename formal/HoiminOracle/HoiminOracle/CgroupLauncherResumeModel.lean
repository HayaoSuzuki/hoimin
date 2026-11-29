namespace HoiminOracle.CgroupLauncherResume

inductive Identity | launcher | replacement
  deriving DecidableEq

def resume (captured : Option Identity) (numericChild : Identity)
    (stoppedNow descriptorWorks : Bool) : Option Identity :=
  match captured with
  | some owner => if descriptorWorks then some owner else none
  | none => if stoppedNow && decide (numericChild = .launcher) then some numericChild else none

theorem descriptor_keeps_the_original_target (numericChild : Identity) (stoppedNow : Bool) :
    resume (some .launcher) numericChild stoppedNow true = some .launcher := rfl

theorem descriptor_failure_cannot_select_numeric_target (numericChild : Identity) (stoppedNow : Bool) :
    resume (some .launcher) numericChild stoppedNow false = none := rfl

theorem unchecked_numeric_child_cannot_be_resumed (numericChild : Identity) (descriptorWorks : Bool) :
    resume none numericChild false descriptorWorks = none := rfl

theorem numeric_resume_requires_the_current_stopped_child (numericChild target : Identity)
    (stoppedNow descriptorWorks : Bool)
    (sent : resume none numericChild stoppedNow descriptorWorks = some target) :
    stoppedNow = true ∧ numericChild = .launcher ∧ target = .launcher := by
  cases numericChild <;> cases stoppedNow <;> simp_all [resume, eq_comm]

end HoiminOracle.CgroupLauncherResume
