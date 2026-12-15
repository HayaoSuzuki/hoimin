import HoiminOracle.WorkerSettlementRecoveryInterruptSchedulerArchive

namespace HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.Receipt

open Archive (combine session)
open HoiminOracle.DiskGuard (resumeAfterDelivery)

-- The archive worker has already entered one filesystem operation.
-- A stopped read cannot authorize publication. An installation that
-- passed admission can still succeed after the waiter leaves.
inductive Point | readback | install
  deriving Repr, DecidableEq

inductive Result | saved | refused | timeout | interrupted | unconfirmed (cancel : Bool)
  deriving Repr, DecidableEq

def Result.override : Result → Option Nat
  | .saved => none
  | .timeout => some 4
  | .interrupted | .unconfirmed true => some 130
  | .refused | .unconfirmed false => some 2

structure Trial where
  point : Point
  cancel : Bool
  late : Bool
  occupied : Bool
  complete : Bool
  commit : Bool
  deriving Repr, DecidableEq

def Trial.stored (t : Trial) :=
  session (if t.commit then .ready else .commit) t.complete

def Trial.installed (t : Trial) :=
  (!t.cancel && !t.late || t.point == .install) && !t.occupied

def Trial.receipt (t : Trial) : Result :=
  if t.installed then .saved
  else if t.cancel then .interrupted
  else if t.late && t.point == .readback then .timeout
  else .refused

def Trial.returned (t : Trial) : Result :=
  if !t.late then t.receipt
  else if t.point == .install then .unconfirmed t.cancel
  else if t.cancel then .interrupted
  else .timeout

def Trial.exitCode (t : Trial) := combine t.stored.exitCode t.returned.override

theorem cannot_replace (t : Trial) (occupied : t.occupied = true) :
    t.installed = false := by simp [Trial.installed, occupied]

theorem late_install (t : Trial) (late : t.late = true) (install : t.point = .install) :
    t.returned = .unconfirmed t.cancel ∧ t.installed = !t.occupied ∧
    t.exitCode = some (if t.cancel then 130 else 2) := by
  rcases t with ⟨point, cancel, wait, occupied, complete, commit⟩
  cases point <;> cases wait <;> try contradiction
  cases cancel <;> cases complete <;> cases commit <;>
    simp [Trial.exitCode, Trial.returned, Trial.installed] <;> rfl

theorem stopped_read (t : Trial) (read : t.point = .readback) (stop : t.cancel || t.late) :
    t.installed = false ∧ t.returned = (if t.cancel then .interrupted else .timeout) := by
  rcases t with ⟨point, cancel, wait, occupied, complete, commit⟩
  cases point <;> cases cancel <;> cases wait <;> simp_all [Trial.returned, Trial.receipt,
    Trial.installed]

theorem success_after_cancel (t : Trial) (install : t.point = .install)
    (ready : t.late = false) (vacant : t.occupied = false) (cancel : t.cancel = true) :
    t.returned = .saved ∧ t.exitCode = t.stored.exitCode := by
  have saved : t.returned = .saved := by
    simp [Trial.returned, Trial.receipt, Trial.installed, install, ready, vacant, cancel]
  simp only [Trial.exitCode, saved, Result.override, true_and]
  cases t.stored.exitCode with
  | none => rfl
  | some n => simp [combine] <;> split <;> simp_all

theorem resume (t : Trial) :
    let next := resumeAfterDelivery t.stored t.complete
    next.resumesPrior = !(t.commit && t.complete) ∧
    next.executesMore = (t.commit || !t.complete) := by
  rcases t with ⟨_, _, _, _, complete, commit⟩
  cases complete <;> cases commit <;> exact ⟨rfl, rfl⟩

-- The Quint publication model takes a numeric run result. The receipt
-- override is combined with that result, never with an already replaced
-- command exit. An unconfirmed installation has its own handoff status.
def publicationExit (run : Nat) (r : Result) : Nat :=
  if run == 130 || r == .interrupted || r == .unconfirmed true then 130
  else if r == .saved then run
  else if r == .timeout && run != 2 then 4 else 2

theorem publication (run : Nat) (r : Result) :
    combine (some run) r.override = some (publicationExit run r) := by
  rcases r with _ | _ | _ | _ | (_ | _) <;>
    simp [publicationExit, Result.override, combine] <;>
    split <;> simp_all

end HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.Receipt
