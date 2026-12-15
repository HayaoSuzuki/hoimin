import HoiminOracle.ReportExportAudit
import HoiminOracle.WorkerSettlementRecoveryInterruptSchedulerReceiptCases

namespace HoiminOracle.ReportExport.Receipts

open WorkerSettlement.Recovery.Interrupt.Scheduler
open WorkerSettlement.Recovery.Interrupt.Scheduler.Receipt (Trial)

-- Use only transitions of the finite graph. A single staged unit
-- represents the validated frame, independent of its encoded length.
private def advance (s : State) (events : List Action) : Option State := do
  let mut current := s
  for a in events do
    guard (actions.contains a)
    current ← step current a
  return current

structure Run where
  paused : State
  returned : State
  settled : State

private def compete (s : State) (occupied : Bool) :=
  if occupied then advance s [.compete] else some s

private def finish (s : State) (t : Trial) : Option State := do
  let mut current := s
  if current.operation == .reading then
    current ← advance current [.finishRead true]
    if current.output.phase == .checked then
      current ← advance current [.beginInstall]
  if current.operation == .installing then
    -- The finite export model sees one installation. A retry denied
    -- by the CLI gate is a failed installation, with no new link.
    let link := t.point == .fallback
    let passed := !link || (t.release 1 0).attempted
    current ← advance current [.finishInstall passed (passed && link)]
  if current.alias == .owned then
    current ← advance current [.settleAlias true]
  if current.output.temporary then
    current ← advance current [.cancel, .discard]
  if current.unconfirmed.isNone && current.output.command.isNone then
    current ← advance current [.finishCommand]
  return current

def replay (t : Trial) : Option Run := do
  let read ← advance {} [.start (!t.complete), .finishRun, .reserve false, .settle true, .close,
    .beginSync, .finishSync true, .beginRead]
  let paused ← if t.point == .readback then some read
    else advance read [.finishRead true, .beginInstall]
  let mut s ← compete paused (t.occupied && !t.late)
  if s.operation == .reading && (t.cancel || t.late) then
    s ← advance s [.stop t.cancel]
  if !t.late then
    let done ← finish s t
    return ⟨paused, done, done⟩
  let returned ← if s.operation == .reading then advance s [.finishCommand]
    else advance s [.stopWaiting t.cancel]
  -- A competitor arriving after a stopped read is outside the
  -- publication protocol, which has already recorded the refusal.
  let released ← compete returned (t.occupied && returned.operation == .installing)
  return ⟨paused, returned, ← finish released t⟩

def waiter (s : State) (cancel : Bool) : Option Receipt.Result :=
  match s.unconfirmed, s.output.result with
  | some code, _ => some (.unconfirmed (code == 130))
  | none, .saved => some .saved
  | none, .failed f => some (
    if cancel || f == .interrupt then .interrupted
    else if f == .deadline then .timeout else .refused)
  | none, .pending => none

def protocolCode (s : State) : Option Nat := s.unconfirmed.orElse fun _ => s.output.command

def shell (t : Trial) (s : State) :=
  (waiter s t.cancel).bind fun result =>
    Archive.combine (if t.closeExpired then none else t.stored.exitCode) result.override

inductive Difference | same | expiry | commit | interruption
  deriving Repr, DecidableEq

-- The standalone command starts with the live summary's exit. It has
-- no SQLite result, resource close or interrupt observed during install.
def difference (t : Trial) : Difference :=
  if t.late then
    if !t.commit && !t.cancel then .expiry else .same
  else if t.installed then
    if !t.commit then .commit else .same
  else if t.point != .readback && t.cancel then .interruption
  else .same

def comparison (t : Trial) (s : State) : Bool :=
  match difference t with
  | .same => protocolCode s == t.shellExit
  | .expiry => (protocolCode s == some (if t.point == .readback then 4 else 2)) &&
      t.shellExit.isNone
  | .commit => (protocolCode s == some (if t.complete then 0 else 4)) && t.shellExit == some 2
  | .interruption => protocolCode s == some 2 && t.shellExit == some 130

def agrees (t : Trial) (run : Run) : Bool :=
  let a := run.paused
  let b := run.returned
  let c := run.settled
  let collision := t.occupied && !(t.late && t.point == .readback)
  let report := if t.complete then ReportPublication.complete else ReportPublication.incomplete
  let destination := if t.installed then ReportPublication.Entry.published 1 report.data
    else if collision then .existing 42 else .vacant
  a.operation == (if t.point == .readback then .reading else .installing) &&
    a.output.temporary && a.budget.staged == 1 && a.budget.pending == 0 &&
    a.output.destination == .vacant && a.output.run == .summary (if t.complete then 0 else 4) &&
    b.output.temporary == t.late && b.budget.staged == (if t.late then 1 else 0) &&
    (b.output.result == .saved) == (!t.late && t.installed) &&
    (b.output.result == .pending) == b.unconfirmed.isSome &&
    waiter b t.cancel == some t.returned && shell t b == t.shellExit &&
    comparison t b && ((protocolCode b == t.shellExit) == (difference t == .same)) &&
    protocolCode b == protocolCode c && Audit.exporting.terminal c &&
    c.output.destination == destination && c.alias == .absent &&
    c.budget.staged == 0 && c.budget.published == (if t.installed then 1 else 0) &&
    (c.output.result == .saved) == t.installed

def certificate (t : Trial) : Bool := (replay t).any (agrees t)

theorem correspondence (t : Trial) : certificate t = true := by
  have checked : ReceiptCases.trials.all certificate = true := by decide +kernel
  exact List.all_eq_true.mp checked t (ReceiptCases.exhaustive t)

theorem projected_exit (t : Trial) :
    ∃ r, replay t = some r ∧ shell t r.returned = t.shellExit ∧
      (protocolCode r.returned = t.shellExit ↔ difference t = .same) ∧
      (r.settled.output.result = .saved ↔ t.installed = true) := by
  have h := correspondence t
  cases eq : replay t with
  | none => simp [certificate, eq] at h
  | some r =>
    refine ⟨r, rfl, ?_⟩
    simp [certificate, eq, agrees] at h
    grind

def audit : IO Unit := do
  for t in ReceiptCases.trials do
    unless certificate t do throw (IO.userError s!"export disagreement {repr t}")
  for kind in [Difference.same, .expiry, .commit, .interruption] do
    let n := (ReceiptCases.trials.filter fun t => difference t == kind).length
    IO.println s!"ReportExport: {repr kind} in {n} CLI histories"

end HoiminOracle.ReportExport.Receipts
