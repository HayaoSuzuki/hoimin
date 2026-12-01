namespace HoiminOracle.ReduceOutputCapacityScan

inductive Scan
  | reading | withinPolicy | denied | joined
  deriving DecidableEq

inductive Decision
  | waiting | accepted | rejected | deadline | interrupted | diskStopped
  deriving DecidableEq

def observe (cutoff tick : Nat) (signal disk : Bool) (scan : Scan) : Decision :=
  if cutoff ≤ tick then .deadline
  else if signal then .interrupted
  else if disk then .diskStopped
  else match scan with
    | .withinPolicy => .accepted
    | .denied => .rejected
    | .reading | .joined => .waiting

/-- Once refused, late replies have no authority to advance the artifact. -/
def receive (prior : Decision) (cutoff tick : Nat) (signal disk : Bool) (scan : Scan) :
    Decision :=
  match prior with
  | .waiting => observe cutoff tick signal disk scan
  | decided => decided

def refused (decision : Decision) : Bool :=
  match decision with
  | .rejected | .deadline | .interrupted | .diskStopped => true
  | .waiting | .accepted => false

def mayReclaim (decision : Decision) (scan : Scan) (staged : Bool) : Bool :=
  refused decision && decide (scan = .joined) && !staged

theorem held_scan_cannot_delay_a_deadline (cutoff tick : Nat) (signal disk : Bool)
    (scan : Scan) (expired : cutoff ≤ tick) :
    observe cutoff tick signal disk scan = .deadline := by
  simp [observe, expired]

theorem signals_outweigh_a_scan_reply (cutoff tick : Nat) (disk : Bool)
    (scan : Scan) (before : tick < cutoff) :
    observe cutoff tick true disk scan = .interrupted := by
  simp [observe, Nat.not_le.mpr before]

theorem early_disk_stop_outweighs_a_scan_reply (cutoff tick : Nat) (scan : Scan)
    (before : tick < cutoff) : observe cutoff tick false true scan = .diskStopped := by
  simp [observe, Nat.not_le.mpr before]

theorem acceptance_requires_a_timely_policy_check (cutoff tick : Nat) (signal disk : Bool)
    (scan : Scan) :
    observe cutoff tick signal disk scan = .accepted ↔
      tick < cutoff ∧ signal = false ∧ disk = false ∧ scan = .withinPolicy := by
  by_cases expired : cutoff ≤ tick
  · simp [observe, expired, Nat.not_lt.mpr expired]
  · have before := Nat.lt_of_not_ge expired
    cases signal <;> cases disk <;> cases scan <;> simp [observe, expired, before]

theorem refusal_survives_late_measurement (decision : Decision) (cutoff tick : Nat)
    (signal disk : Bool) (denial : refused decision = true) :
    receive decision cutoff tick signal disk .withinPolicy = decision := by
  cases decision <;> simp_all [refused, receive]

theorem reclamation_requires_join_and_discard (decision : Decision) (scan : Scan) (staged : Bool)
    (reclaimed : mayReclaim decision scan staged = true) :
    refused decision = true ∧ scan = .joined ∧ staged = false := by
  simpa [mayReclaim, Bool.and_eq_true, and_assoc] using reclaimed

private def waitForScan (cutoff tick : Nat) (scan : Scan) : Decision :=
  if scan = .reading then .waiting else observe cutoff tick false false scan

example : waitForScan 10 10 .reading ≠ observe 10 10 false false .reading := by decide
example : refused .deadline ≠ mayReclaim .deadline .reading true := by decide

end HoiminOracle.ReduceOutputCapacityScan

namespace HoiminOracle.ReduceTrialOutputPermits

inductive Permit
  | copy | postCopyScan

def grant (permit : Permit) (attached : Bool) (cutoff tick : Nat)
    (preflightFits copied liveSamplePassed : Bool) : Bool :=
  attached && decide (tick < cutoff) &&
    match permit with
    | .copy => preflightFits
    | .postCopyScan => copied && liveSamplePassed

theorem an_abandoned_wait_grants_neither_permit (permit : Permit) (cutoff tick : Nat)
    (preflightFits copied liveSamplePassed : Bool) :
    grant permit false cutoff tick preflightFits copied liveSamplePassed = false := rfl

theorem a_permit_requires_time_remaining (permit : Permit) (cutoff tick : Nat)
    (attached preflightFits copied liveSamplePassed : Bool)
    (expired : cutoff ≤ tick) :
    grant permit attached cutoff tick preflightFits copied liveSamplePassed = false := by
  simp [grant, Nat.not_lt.mpr expired]

theorem copy_requires_a_passing_preflight (cutoff tick : Nat)
    (attached preflightFits copied liveSamplePassed : Bool)
    (granted : grant .copy attached cutoff tick preflightFits copied liveSamplePassed = true) :
    preflightFits = true := by
  simp [grant, Bool.and_eq_true, and_assoc] at granted
  exact granted.2.2

theorem post_copy_scan_requires_a_complete_copy_and_live_sample (cutoff tick : Nat)
    (attached preflightFits copied liveSamplePassed : Bool)
    (granted : grant .postCopyScan attached cutoff tick preflightFits copied liveSamplePassed = true) :
    copied = true ∧ liveSamplePassed = true := by
  simp [grant, Bool.and_eq_true, and_assoc] at granted
  exact granted.2.2

example : grant .postCopyScan true 10 3 true true false = false := by decide

end HoiminOracle.ReduceTrialOutputPermits
