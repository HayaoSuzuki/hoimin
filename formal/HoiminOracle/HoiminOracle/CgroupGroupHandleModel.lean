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

inductive Call where
  | readMembership | checkAuthority | sendSignal | scanMembers
  deriving DecidableEq

def groupPlan (member authorized : Bool) : List Call :=
  if !member then [.readMembership, .scanMembers]
  else if !authorized then [.readMembership, .checkAuthority, .scanMembers]
  else [.readMembership, .checkAuthority, .sendSignal, .scanMembers]

def admittedCalls (budget : Nat) (member authorized : Bool) : List Call :=
  (groupPlan member authorized).take budget

theorem admitted_group_work_fits_budget (budget : Nat) (member authorized : Bool) :
    (admittedCalls budget member authorized).length ≤ budget := by
  rw [admittedCalls, List.length_take]
  exact Nat.min_le_left _ _

theorem zero_budget_stops_before_group_membership (member authorized : Bool) :
    admittedCalls 0 member authorized = [] := by
  simp [admittedCalls]

theorem expiry_after_membership_does_not_start_root_check :
    admittedCalls 1 true true = [.readMembership] := rfl

theorem expiry_after_authority_does_not_send_or_start_members :
    admittedCalls 2 true true = [.readMembership, .checkAuthority] := rfl

theorem revoked_root_keeps_member_fallback_with_budget :
    admittedCalls 3 true false = [.readMembership, .checkAuthority, .scanMembers] := rfl

example : Call.sendSignal ∈ groupPlan true true ∧
    Call.sendSignal ∉ admittedCalls 2 true true := by decide

end HoiminOracle.CgroupGroupHandle
