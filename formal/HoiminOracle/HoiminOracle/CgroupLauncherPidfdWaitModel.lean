namespace HoiminOracle.CgroupLauncherPidfdWait

inductive DescriptorReply | observed | unsupported | lost | interrupted
  deriving DecidableEq

structure Check where
  numericRead : Bool
  confirmed : Bool
  deriving DecidableEq

def observe (reply : Option DescriptorReply) (stopped liveBefore liveAfter : Bool) : Check :=
  match reply with
  | none => ⟨true, stopped⟩
  | some .observed => ⟨false, stopped && liveAfter⟩
  | some .unsupported => ⟨liveBefore, liveBefore && stopped && liveAfter⟩
  | some .lost | some .interrupted => ⟨false, false⟩

theorem supported_descriptor_observation_does_not_read_the_number (reply : DescriptorReply)
    (supported : reply ≠ .unsupported) (stopped before after : Bool) :
    (observe (some reply) stopped before after).numericRead = false := by
  cases reply <;> simp_all [observe]

theorem legacy_numeric_read_requires_a_live_descriptor (stopped before after : Bool)
    (read : (observe (some .unsupported) stopped before after).numericRead = true) : before = true := read

theorem legacy_confirmation_requires_descriptor_liveness_before_and_after (stopped before after : Bool)
    (confirmed : (observe (some .unsupported) stopped before after).confirmed = true) :
    before = true ∧ after = true := by
  revert confirmed
  cases stopped <;> cases before <;> cases after <;> decide

end HoiminOracle.CgroupLauncherPidfdWait
