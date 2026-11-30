namespace HoiminOracle.ReduceTrialSpoolRemoval

inductive Worker
  | queued | unlinking | removed | failed | skipped | joined
  deriving DecidableEq

inductive Outcome
  | waiting | success | ioFailure | deadline | interrupted | diskStopped | abandoned
  deriving DecidableEq

structure State where
  worker : Worker
  outcome : Outcome
  recorded : Bool
  spool : Bool
  deriving DecidableEq

def decideAt (cutoff tick : Nat) (signal disk : Bool) (worker : Worker) : Outcome :=
  if cutoff ≤ tick then .deadline
  else if signal then .interrupted
  else if disk then .diskStopped
  else match worker with
    | .removed => .success
    | .failed => .ioFailure
    | _ => .waiting

def requestUnlink (s : State) (cutoff tick : Nat) (disk : Bool) : State :=
  if s.worker = .queued ∧ s.outcome = .waiting ∧ tick < cutoff ∧ disk = false then
    { s with worker := .unlinking }
  else s

def observe (s : State) (cutoff tick : Nat) (signal disk : Bool) : State :=
  if s.outcome = .waiting then
    { s with outcome := decideAt cutoff tick signal disk s.worker }
  else s

def abandon (s : State) : State :=
  if s.outcome = .waiting then { s with outcome := .abandoned } else s

def complete (s : State) (removed : Bool) : State :=
  if s.worker = .unlinking then
    { s with worker := if removed then .removed else .failed, spool := !removed }
  else s

def permitsReclaim (s : State) : Bool :=
  decide (s.worker = .joined ∧ s.outcome ≠ .waiting)

theorem expired_queue_does_not_begin (s : State) (cutoff tick : Nat) (disk : Bool)
    (expired : cutoff ≤ tick) : requestUnlink s cutoff tick disk = s := by
  simp [requestUnlink, Nat.not_lt.mpr expired]

theorem dropping_the_wait_preserves_observation_and_prevents_new_unlink
    (s : State) (cutoff tick : Nat) (disk : Bool) (waiting : s.outcome = .waiting) :
    (abandon s).recorded = s.recorded ∧
      requestUnlink (abandon s) cutoff tick disk = abandon s := by
  simp [abandon, waiting, requestUnlink]

theorem held_unlink_does_not_hide_deadline (s : State) (cutoff tick : Nat) (signal disk : Bool)
    (waiting : s.outcome = .waiting) (expired : cutoff ≤ tick) :
    (observe s cutoff tick signal disk).outcome = .deadline := by
  simp [observe, waiting, decideAt, expired]

theorem held_unlink_does_not_hide_interrupt (s : State) (cutoff tick : Nat) (disk : Bool)
    (waiting : s.outcome = .waiting) (early : tick < cutoff) :
    (observe s cutoff tick true disk).outcome = .interrupted := by
  simp [observe, waiting, decideAt, Nat.not_le.mpr early]

theorem wait_preserves_observation (s : State) (cutoff tick : Nat) (signal disk : Bool) :
    (observe s cutoff tick signal disk).recorded = s.recorded := by
  unfold observe
  split <;> rfl

theorem unlink_reply_preserves_observation_and_stop (s : State) (removed : Bool) :
    (complete s removed).recorded = s.recorded ∧ (complete s removed).outcome = s.outcome := by
  unfold complete
  split <;> exact ⟨rfl, rfl⟩

theorem reclamation_requires_join (s : State) (reclaim : permitsReclaim s = true) :
    s.worker = .joined := by
  have settled : s.worker = .joined ∧ s.outcome ≠ .waiting := of_decide_eq_true reclaim
  exact settled.1

private def held : State := ⟨.unlinking, .waiting, true, true⟩
private def ignoreHeldUnlink (s : State) (cutoff tick : Nat) : State :=
  if s.worker = .unlinking then s else observe s cutoff tick false false

example : (ignoreHeldUnlink held 10 10).outcome ≠
    (observe held 10 10 false false).outcome := by decide
example : ({ held with outcome := .deadline, recorded := false } : State) ≠
    observe held 10 10 false false := by decide
example : permitsReclaim (observe held 10 10 false false) = false := by decide

end HoiminOracle.ReduceTrialSpoolRemoval
