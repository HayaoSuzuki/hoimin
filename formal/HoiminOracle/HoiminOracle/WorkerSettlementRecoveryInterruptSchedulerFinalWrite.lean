import HoiminOracle.WorkerSettlementRecoveryInterruptSchedulerFinalization

namespace HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.FinalWrite

open HoiminOracle.DiskGuard (DeliveryEvidence SessionDelivery resumeAfterDelivery)
open Finalization (acknowledge prefixReplies pendingReplies)

-- The first failing operation on the final JSONL record. An unframed
-- document parses as JSON, but has no terminating newline. A failed
-- record flush leaves the complete line visible to a collecting writer.
inductive Record | body | newline | flush | ok
  deriving DecidableEq, Repr

inductive Frame | fragment | document | line
  deriving DecidableEq, Repr

def frame : Record → Frame
  | .body => .fragment
  | .newline => .document
  | .flush | .ok => .line

inductive Action | body | newline | recordFlush | stdout | stderr
  deriving DecidableEq, Repr

def attempts (r : Record) : List Action :=
  (match r with
    | .body => [.body]
    | .newline => [.body, .newline]
    | _ => [.body, .newline, .recordFlush]) ++ [.stdout, .stderr]

-- The explicit flush tries both streams and returns the stdout error
-- first. The record flush is internal to the report handler.
structure Trial where
  issue : Option Issue
  capacity : Bool
  record : Record
  stdout : Bool
  stderr : Bool
  cleanup : Bool
  commit : Bool
  deriving DecidableEq, Repr

def Trial.delivery (t : Trial) : DeliveryEvidence :=
  ⟨t.capacity, t.record == .ok, t.stdout && t.stderr, t.cleanup⟩

def Trial.ack (t : Trial) := acknowledge t.issue t.delivery

inductive Fault | deferred | capacity | body | newline | recordFlush | stdout | stderr | cleanup
  deriving DecidableEq, Repr

def recordErrors : Record → List Fault
  | .body => [.body]
  | .newline => [.newline]
  | .flush => [.recordFlush]
  | .ok => []

def flushErrors (out err : Bool) : List Fault :=
  if !out then [.stdout] else if !err then [.stderr] else []

def faults (t : Trial) : List Fault :=
  (if t.issue == some .deferred then [.deferred] else []) ++
  (if t.capacity then [] else [.capacity]) ++ recordErrors t.record ++
  flushErrors t.stdout t.stderr ++ (if t.cleanup then [] else [.cleanup])

-- Project the detailed errors onto the four stages of the earlier
-- delivery model. Execution cleanup precedes those stages.
def Fault.stage : Fault → Option HoiminOracle.DiskGuard.DeliveryError
  | .deferred => none
  | .capacity => some .capacity
  | .body | .newline | .recordFlush => some .write
  | .stdout | .stderr => some .flush
  | .cleanup => some .cleanup

theorem error_order (t : Trial) :
  (faults t).filterMap Fault.stage = HoiminOracle.DiskGuard.deliveryErrors t.delivery := by
  have recStage (r : Record) : (recordErrors r).filterMap Fault.stage =
      if r == .ok then [] else [HoiminOracle.DiskGuard.DeliveryError.write] := by cases r <;> rfl
  have flushStage (a b : Bool) : (flushErrors a b).filterMap Fault.stage =
      if a && b then [] else [HoiminOracle.DiskGuard.DeliveryError.flush] := by cases a <;> cases b <;> rfl
  have skip : (if t.issue == some Issue.deferred then [Fault.deferred] else []).filterMap
      Fault.stage = [] := by split <;> rfl
  simp only [faults, List.filterMap_append, skip, recStage, flushStage, List.nil_append]
  simp only [HoiminOracle.DiskGuard.deliveryErrors, HoiminOracle.DiskGuard.deliveryErrorOrder,
    Trial.delivery]
  cases t.capacity <;> cases t.cleanup <;> cases (t.record == Record.ok) <;>
    cases (t.stdout && t.stderr) <;> rfl

-- Start after the session rejected a candidate save. The result was
-- counted and reported, but this fresh run has no durable candidate row.
-- The error exit is inherited from the machine even on a failed close.
def session (t : Trial) (exitCode : Nat) : SessionDelivery :=
  { reportComplete := if frame t.record == .line then some false else none
    finishRequested := t.ack
    finished := t.ack && t.commit
    complete := false
    exitCode := if t.ack then some exitCode else none }

def close (commit : Bool) : Input := if commit then .ack else .fail

def sent (t : Trial) :=
  prefixReplies t.issue ++ if t.ack then [.ack, close t.commit] else []

def missing (t : Trial) := pendingReplies true false t.issue t.delivery

theorem explicit_flush (r : Record) : [Action.stdout, .stderr] <:+ attempts r := by
  exact ⟨_, rfl⟩

theorem both_fail : flushErrors false false = [.stdout] := rfl

theorem gate (t : Trial) :
    t.ack = true ↔ t.issue ≠ some .deferred ∧ t.capacity ∧ t.record = .ok ∧
      t.stdout ∧ t.stderr ∧ t.cleanup := by
  rw [Trial.ack, Finalization.prerequisites]
  simp [Trial.delivery, and_assoc]

theorem errors_empty (t : Trial) : faults t = [] ↔ t.ack = true := by
  rw [gate]
  have recOK : recordErrors t.record = [] ↔ t.record = .ok := by cases t.record <;> simp [recordErrors]
  have flushOK : flushErrors t.stdout t.stderr = [] ↔ t.stdout ∧ t.stderr := by
    cases t.stdout <;> cases t.stderr <;> simp [flushErrors]
  simp [faults, recOK, flushOK, and_assoc]

theorem machine (t : Trial) :
    let last := if t.ack then Mode.done else .report t.issue
    Recovery.run true (.cleanup false) (sent t) = some last ∧
    Recovery.run true (.cleanup false) (sent t ++ missing t) = some .done ∧
    (missing t).length = rank true last := by
  unfold sent missing pendingReplies
  rw [← Trial.ack]
  cases t.ack <;> cases t.commit <;> rcases t.issue with _ | (_ | _) <;>
    exact ⟨rfl, rfl, rfl⟩

theorem durable (t : Trial) (exitCode : Nat) :
    (session t exitCode).finished = true ↔ faults t = [] ∧ t.commit := by
  simp [session, errors_empty]

theorem retry (t : Trial) (exitCode : Nat) :
    let next := resumeAfterDelivery (session t exitCode) false
    next.resumesPrior = true ∧ next.executesMore = true := ⟨rfl, rfl⟩

theorem visible_without_ack (t : Trial) (bad : t.record = .flush) (exitCode : Nat) :
    (session t exitCode).reportComplete = some false ∧
    (session t exitCode).finishRequested = false ∧ (missing t).length = 2 := by
  have no : t.ack = false := by simp [← Bool.not_eq_true, gate, bad]
  unfold missing pendingReplies
  rw [← Trial.ack]
  simp [session, bad, frame, no, Finalization.remaining]

-- The older delivery abstraction records whether handle returned Ok.
-- Its session flags still agree when execution cleanup is not deferred.
-- Its report flag misses bytes already accepted before a flush failure.
theorem session_flags (t : Trial) (code : Nat) (clean : t.issue ≠ some .deferred) :
    let before := HoiminOracle.DiskGuard.deliverSession t.delivery false t.commit
    let after := session t code
    after.finishRequested = before.finishRequested ∧ after.finished = before.finished ∧
    after.complete = before.complete := by
  have ok : (t.issue != some .deferred) = true := by simpa using clean
  simp [session, Trial.ack, acknowledge, ok, HoiminOracle.DiskGuard.deliverSession]

theorem failed_record_flush (t : Trial) (code : Nat) (bad : t.record = .flush) :
    (HoiminOracle.DiskGuard.deliverSession t.delivery false t.commit).reportComplete = none ∧
    (session t code).reportComplete = some false := by
  simp [Trial.delivery, bad, session, frame, HoiminOracle.DiskGuard.deliverSession]

theorem close_failure (t : Trial) (code : Nat) (ready : faults t = []) (rejected : t.commit = false) :
    let result := session t code
    result.finishRequested = true ∧ result.finished = false ∧ result.exitCode = some code ∧
    sent t = prefixReplies t.issue ++ [.ack, .fail] ∧ missing t = [] := by
  have yes := (errors_empty t).mp ready
  unfold missing pendingReplies
  rw [← Trial.ack]
  simp [session, sent, close, yes, rejected]

end HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.FinalWrite
