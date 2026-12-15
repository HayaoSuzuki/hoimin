import HoiminOracle.WorkerSettlementRecoveryInterruptSchedulerArchive

namespace HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.Receipt

open Archive (combine session)
open HoiminOracle.DiskGuard (resumeAfterDelivery)

-- The archive worker has already entered one filesystem operation.
-- A stopped read cannot authorize publication. An installation that
-- passed admission can still succeed after the waiter leaves.
inductive Point | readback | install | fallback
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
  else if t.late && t.point != .install then .timeout
  else .refused

def Trial.returned (t : Trial) : Result :=
  if !t.late then t.receipt
  else if t.point != .readback then .unconfirmed t.cancel
  else if t.cancel then .interrupted
  else .timeout

-- On Linux and macOS an unsupported exclusive rename clears the
-- attempted flag before the hard link requests its own admission.
structure Gate where
  stopped : Bool
  attempted : Bool
  deriving DecidableEq

inductive Event | stop | unsupported | request (now : Nat)

def Gate.step (deadline : Nat) (g : Gate) : Event → Gate
  | .stop => { g with stopped := true }
  | .unsupported => { g with attempted := false }
  | .request now =>
    if g.stopped || now ≥ deadline then g else { g with attempted := true }

theorem no_retry (deadline : Nat) (events : List Event) :
    events.foldl (Gate.step deadline) ⟨true, false⟩ = ⟨true, false⟩ := by
  induction events with
  | nil => rfl
  | cons e _ ih => cases e <;> exact ih

theorem retry_after_stop (g : Gate) (deadline : Nat) (events : List Event) :
    ([Event.stop, .unsupported] ++ events).foldl (Gate.step deadline) g = ⟨true, false⟩ ∧
    ([Event.unsupported, .stop] ++ events).foldl (Gate.step deadline) g = ⟨true, false⟩ :=
  ⟨no_retry deadline events, no_retry deadline events⟩

theorem admission (g : Gate) (deadline now : Nat) :
    ((g.step deadline .unsupported).step deadline (.request now)).attempted = true ↔
      g.stopped = false ∧ now < deadline := by
  rcases g with ⟨stopped, attempted⟩
  cases stopped <;> by_cases h : now < deadline <;>
    simp [Gate.step, h, Nat.not_le_of_lt, Nat.le_of_not_lt]

-- At the pause, only a read lacks admission. A direct installation
-- keeps its authorization. A failed rename must request it again.
def Trial.gate (t : Trial) : Gate :=
  ⟨t.cancel || t.late, t.point != .readback⟩

def Trial.release (t : Trial) (deadline now : Nat) : Gate :=
  match t.point with
  | .readback => t.gate.step deadline (.request now)
  | .install => t.gate
  | .fallback => (t.gate.step deadline .unsupported).step deadline (.request now)

theorem install_projection (t : Trial) (deadline now : Nat)
    (timely : t.late = false → now < deadline) :
    ((t.release deadline now).attempted && !t.occupied) = t.installed := by
  rcases t with ⟨point, cancel, late, occupied, _, _⟩
  cases point <;> cases cancel <;> cases late <;>
    simp_all [Trial.release, Trial.gate, Trial.installed, Gate.step, Nat.not_le_of_lt]

def Trial.blocked (t : Trial) := t.gate.stopped && t.point != .install

theorem blocked_projection (t : Trial) (deadline now : Nat)
    (timely : t.late = false → now < deadline) :
    (!(t.release deadline now).attempted) = t.blocked := by
  rcases t with ⟨point, cancel, late, occupied, _, _⟩
  cases point <;> cases cancel <;> cases late <;>
    simp_all [Trial.release, Trial.gate, Trial.blocked, Gate.step, Nat.not_le_of_lt]

theorem blocked_cannot_install (t : Trial) (stop : t.blocked = true) :
    t.installed = false := by
  have denied := (blocked_projection t 1 0 (fun _ => Nat.zero_lt_one)).trans stop
  rw [← install_projection t 1 0 (fun _ => Nat.zero_lt_one)]
  cases h : (t.release 1 0).attempted <;> simp_all

theorem late_fallback (t : Trial) (late : t.late = true) (retry : t.point = .fallback) :
    t.gate.attempted = true ∧ t.returned = .unconfirmed t.cancel ∧
      t.installed = false := by
  simp [Trial.gate, Trial.returned, Trial.installed, late, retry]

def Trial.exitCode (t : Trial) := combine t.stored.exitCode t.returned.override

-- The archive wait runs inside the resource close budget. When a
-- session commit failed, that budget started at the failed effect.
-- Assume the run deadline is still in the future when archival begins.
structure Timing where
  deadline : Nat
  grace : Nat
  failedAt : Nat
  cancelledAt : Nat

def Timing.outer (w : Timing) (commit : Bool) :=
  (if commit then w.deadline else w.failedAt) + w.grace

def Timing.waitUntil (w : Timing) (commit cancel : Bool) :=
  let limit := min w.deadline (w.outer commit)
  if cancel then min limit (w.cancelledAt + w.grace) else limit

theorem shared_cutoff (w : Timing) (early : w.failedAt + w.grace ≤ w.deadline)
    (positive : 0 < w.grace) (later : w.failedAt ≤ w.cancelledAt) (commit cancel : Bool) :
    (w.outer commit ≤ w.waitUntil commit cancel ↔ commit = false) := by
  cases commit <;> cases cancel <;> simp [Timing.outer, Timing.waitUntil] <;> omega

-- Keep exitCode as the numeric publication projection. The shell has
-- a separate Err path and can lose the remaining diagnostic window.
def Trial.closeExpired (t : Trial) := t.late && !t.commit

theorem cutoff_projection (w : Timing) (early : w.failedAt + w.grace ≤ w.deadline)
    (positive : 0 < w.grace) (later : w.failedAt ≤ w.cancelledAt) (t : Trial) :
    (t.late && decide (w.outer t.commit ≤ w.waitUntil t.commit t.cancel)) =
      t.closeExpired := by
  simp [Trial.closeExpired, shared_cutoff w early positive later]

def Trial.shellExit (t : Trial) :=
  combine (if t.closeExpired then none else t.stored.exitCode) t.returned.override

-- The caller can see the session and the waiter result before the
-- worker returns. Can these observations determine eventual publication?
def Trial.observation (t : Trial) := (t.stored, t.shellExit, t.returned)

def Result.confirmed : Result → Bool
  | .unconfirmed _ => false
  | _ => true

theorem confirmed_iff_known (t : Trial) :
    t.returned.confirmed = true ↔
      ∀ u : Trial, u.observation = t.observation → u.installed = t.installed := by
  have saved (s : Trial) (h : s.returned.confirmed = true) :
      s.installed = (s.returned == .saved) := by
    rcases s with ⟨point, cancel, late, occupied, _, _⟩
    cases point <;> cases cancel <;> cases late <;> cases occupied <;>
      first | rfl | contradiction
  constructor
  · intro h u eq
    have same : u.returned = t.returned := congrArg (fun x => x.2.2) eq
    rw [saved u (same.symm ▸ h), saved t h, same]
  · intro known
    by_cases unknown : t.returned.confirmed = true
    · exact unknown
    exfalso
    have pending : t.returned = .unconfirmed t.cancel ∧ t.late = true := by
      clear known
      rcases t with ⟨point, cancel, late, occupied, _, _⟩
      cases point <;> cases cancel <;> cases late <;> cases occupied <;>
        first | exact ⟨rfl, rfl⟩ | exact absurd rfl unknown
    let direct : Trial := ⟨.install, t.cancel, true, false, t.complete, t.commit⟩
    let retry : Trial := { direct with point := .fallback }
    have obs : direct.observation = t.observation := by
      simp only [Trial.observation, Trial.shellExit, Trial.closeExpired, pending.1, pending.2]
      rfl
    have both := (known direct obs).trans (known retry obs).symm
    simp [Trial.installed, direct, retry] at both

theorem in_time (t : Trial) (openWindow : t.closeExpired = false) :
    t.shellExit = t.exitCode := by simp [Trial.shellExit, openWindow, Trial.exitCode]

theorem shared_expiry (t : Trial) (late : t.late = true) (rejected : t.commit = false) :
    t.shellExit = if t.cancel then some 130 else none := by
  rcases t with ⟨point, cancel, wait, occupied, complete, commit⟩
  cases point <;> cases cancel <;> cases wait <;> cases commit <;> first | contradiction | rfl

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
