namespace HoiminOracle.ProcessOwnershipInterrupts

inductive Observation where
  | owned | missing | interrupted | failed
  deriving DecidableEq

inductive Decision where
  | sent | released | missing | failed | interrupted | retry (remaining : Nat)
  deriving DecidableEq

def decide (released : Bool) (observation : Observation) (remaining : Nat) : Decision :=
  if released then .released
  else match observation, remaining with
    | .owned, _ => .sent
    | .missing, _ => .missing
    | .failed, _ => .failed
    | .interrupted, 0 => .interrupted
    | .interrupted, n + 1 => .retry n

def revokes : Decision → Bool
  | .released | .missing => true
  | _ => false

inductive PortableAction where
  | cached (quiescent : Bool) | signal | probeOnly | retryCleanup | continueChecking
  deriving DecidableEq

def portableAction : Option Bool → Decision → PortableAction
  | some quiescent, _ => .cached quiescent
  | none, .sent => .signal
  | none, .released | none, .missing => .probeOnly
  | none, .failed | none, .interrupted => .retryCleanup
  | none, .retry _ => .continueChecking

theorem retry_consumes_one_attempt (released : Bool) (observation : Observation)
    (remaining next : Nat) (retry : decide released observation remaining = .retry next) :
    remaining = next + 1 := by
  cases released <;> cases observation <;> cases remaining <;> simp_all [decide]

theorem send_requires_current_ownership (released : Bool) (observation : Observation)
    (remaining : Nat) (sent : decide released observation remaining = .sent) :
    released = false ∧ observation = .owned := by
  cases released <;> cases observation <;> cases remaining <;> simp_all [decide]

theorem release_prevents_a_retry_from_signaling (observation : Observation) (remaining : Nat) :
    decide true observation remaining = .released := by
  simp [decide]

theorem exhausted_interrupts_preserve_authority :
    decide false .interrupted 0 = .interrupted ∧
    revokes (decide false .interrupted 0) = false := by
  decide

theorem a_missing_child_revokes_authority (remaining : Nat) :
    revokes (decide false .missing remaining) = true := by
  simp [decide, revokes]

theorem portable_probe_only_requires_revocation (decision : Decision)
    (probeOnly : portableAction none decision = .probeOnly) : revokes decision = true := by
  cases decision <;> simp_all [portableAction, revokes]

theorem portable_cleanup_can_retry_after_exhausted_interrupts :
    portableAction none (decide false .interrupted 0) = .retryCleanup := by
  rfl

theorem portable_completed_termination_uses_cached_result (quiescent : Bool) (decision : Decision) :
    portableAction (some quiescent) decision = .cached quiescent := by
  rfl

end HoiminOracle.ProcessOwnershipInterrupts
