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

inductive ProbeAdmission where
  | revoked | timedOut | permitted
  deriving DecidableEq

def admitProbe (released : Bool) (remainingMs : Nat) : ProbeAdmission :=
  if released then .revoked else if remainingMs = 0 then .timedOut else .permitted

theorem permitted_probe_requires_live_authority_and_budget (released : Bool) (remainingMs : Nat) :
    admitProbe released remainingMs = .permitted ↔ released = false ∧ remainingMs ≠ 0 := by
  cases released <;> by_cases expired : remainingMs = 0 <;> simp [admitProbe, expired]

theorem expired_probe_does_not_revoke_live_authority : admitProbe false 0 = .timedOut := rfl

theorem release_precedes_budget_admission (remainingMs : Nat) :
    admitProbe true remainingMs = .revoked := rfl

def retryAdmission (released : Bool) (remainingMs : Nat) (decision : Decision) : Option ProbeAdmission :=
  match decision with
  | .retry _ => some (admitProbe released remainingMs)
  | _ => none

theorem interrupted_probe_checks_fresh_budget (attempts : Nat) :
    retryAdmission false 0 (decide false .interrupted (attempts + 1)) = some .timedOut := rfl

theorem retry_rechecks_revocation (attempts remainingMs : Nat) :
    retryAdmission true remainingMs (decide false .interrupted (attempts + 1)) = some .revoked := rfl

theorem exhausted_probe_requires_no_further_admission (remainingMs : Nat) :
    retryAdmission false remainingMs (decide false .interrupted 0) = none := rfl

end HoiminOracle.ProcessOwnershipInterrupts
