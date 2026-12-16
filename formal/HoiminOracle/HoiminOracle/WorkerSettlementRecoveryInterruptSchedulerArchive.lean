import HoiminOracle.WorkerSettlementRecoveryInterruptSchedulerDeliveryWait

namespace HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.Archive

open HoiminOracle.DiskGuard (SessionDelivery deliverSession resumeAfterDelivery)
open FinalWrite (Action Frame)
open DeliveryWait (Clock)

-- The destination was vacant at admission. The test may occupy it
-- while the writer is paused, before publication can start.
inductive Live
  | ready | capacity | cleanup | commit
  | failed (point : Action)
  | detached (point : Action) (fail : Bool)
  deriving DecidableEq, Repr

def Live.point : Live → Action
  | .failed a | .detached a _ => a
  | _ => .recordFlush

def Live.fails : Live → Bool
  | .failed _ => true
  | .detached _ fail => fail
  | _ => false

def Live.held : Live → Bool
  | .detached .. => true
  | _ => false

def Live.written (l : Live) :=
  !DeliveryWait.inRecord l.point || (!l.held && !l.fails)

def Live.visible (l : Live) :=
  DeliveryWait.observed l.point l.fails l.held == Frame.line

-- A complete summary can be visible even if the handler failed. The
-- final capacity failure modifies the summary before serialization.
def session (l : Live) (allDone : Bool) : SessionDelivery :=
  let evidence : HoiminOracle.DiskGuard.DeliveryEvidence :=
    ⟨l != .capacity, l.written, !l.fails, !l.held && l != .cleanup⟩
  { deliverSession evidence allDone (l != .commit) with
    reportComplete := if l.visible then some (allDone && l != .capacity) else none }

def summaryCode (l : Live) (allDone : Bool) : Nat :=
  if allDone then if l == .capacity then 2 else 0 else 4

inductive Save | installed | unavailable | liveError | interrupted | collision
  deriving DecidableEq, Repr

-- The archive tee consumes stdout only. The outer shell can still take
-- the handler after a failed stderr flush. A detached task owns it.
def save (l : Live) (cancel occupied : Bool) : Save :=
  if l.held then .unavailable
  else if l.fails && l.point != .stderr then .liveError
  else if cancel then .interrupted
  else if occupied then .collision
  else .installed

-- When take_archive returns None, the early return uses the established
-- budget cause. A recovered handler also checks the cancellation flag.
def archiveExit (c : Clock) (receipt : Save) : Option Nat :=
  match receipt with
  | .installed => none
  | .unavailable => some (if c.limit.cause == .cancel then 130 else 2)
  | _ => some (if c.cancel.isSome then 130 else 2)

-- None in the run result denotes Err, while None in the archive result
-- means successful installation. An interrupt can override an outer Err.
def combine (run archive : Option Nat) : Option Nat :=
  match run, archive with
  | _, some 130 | some 130, _ => some 130
  | some 2, _ => some 2
  | some _, some n => some n
  | _, _ => run

structure Outcome where
  stored : SessionDelivery
  receipt : Save
  exitCode : Option Nat

def finish (c : Clock) (l : Live) (allDone occupied : Bool) : Outcome :=
  let stored := session l allDone
  let receipt := save l c.cancel.isSome occupied
  ⟨stored, receipt, combine stored.exitCode (archiveExit c receipt)⟩

theorem session_gate (l : Live) (allDone : Bool) :
    let s := session l allDone
    (s.finishRequested = true ↔ l = .ready ∨ l = .commit) ∧
    (s.finished = true ↔ l = .ready) ∧ (s.complete = true ↔ l = .ready ∧ allDone) := by
  cases l with
  | failed p => cases p <;> cases allDone <;> decide
  | detached p f => cases p <;> cases f <;> cases allDone <;> decide
  | _ => cases allDone <;> decide

theorem wait_projection (p : Action) (fail allDone : Bool) :
    session (.detached p fail) allDone = DeliveryWait.session p fail true allDone ∧
    session (.failed p) allDone = DeliveryWait.session p true false allDone := by
  cases p <;> cases fail <;> cases allDone <;> exact ⟨rfl, rfl⟩

theorem published (l : Live) (cancel occupied : Bool) :
    save l cancel occupied = .installed ↔ l.held = false ∧
      (l.fails = false ∨ l.point = .stderr) ∧ cancel = false ∧ occupied = false := by
  unfold save
  cases l.held <;> cases l.fails <;> cases cancel <;> cases occupied <;> simp <;> split <;> simp

theorem no_overwrite (l : Live) (cancel : Bool) :
    save l cancel true ≠ .installed := by simp [published]

theorem independence (c d : Clock) (l : Live) (allDone occupied other : Bool) :
    (finish c l allDone occupied).stored = (finish d l allDone other).stored := rfl

theorem resume (c : Clock) (l : Live) (allDone occupied : Bool) :
    let next := resumeAfterDelivery (finish c l allDone occupied).stored allDone
    (next.resumesPrior = false ↔ l = .ready ∧ allDone) ∧
    (next.executesMore = true ↔ l = .ready ∨ allDone = false) := by
  have complete := (session_gate l allDone).2.2
  simp only [finish, resumeAfterDelivery, Bool.not_eq_false', Bool.or_eq_true,
    Bool.not_eq_true', complete]
  cases allDone <;> simp

theorem stderr_only (allDone : Bool) :
    save (.failed .stderr) false false = .installed ∧
    (session (.failed .stderr) allDone).finished = false ∧
    save (.failed .stdout) false false = .liveError := ⟨rfl, rfl, rfl⟩

theorem completed_collision (c : Clock) (quiet : c.cancel = none) :
    let result := finish c .ready true true
    result.stored.complete = true ∧ result.receipt = .collision ∧ result.exitCode = some 2 := by
  rcases c with ⟨deadline, grace, cancel⟩
  change cancel = none at quiet
  subst cancel
  exact ⟨rfl, rfl, rfl⟩

theorem late_cancel (deadline atTick grace : Nat) (late : deadline ≤ atTick)
    (p : Action) (fail allDone occupied : Bool) :
    let c : Clock := ⟨deadline, grace, some atTick⟩
    (finish c (.detached p fail) allDone occupied).exitCode = none ∧
    (finish c .ready allDone occupied).exitCode = some 130 := by
  have old := (Grace.late_cancel late grace).2
  simp only [finish, save, Live.held, Live.fails, archiveExit, Clock.limit, old]
  cases p <;> cases fail <;> cases allDone <;> exact ⟨rfl, rfl⟩

end HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.Archive
