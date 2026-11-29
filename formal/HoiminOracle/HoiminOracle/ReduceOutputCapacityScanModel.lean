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
