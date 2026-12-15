import HoiminOracle.ReportExportReceipts

namespace HoiminOracle.ReportCleanup

open WorkerSettlement.Recovery.Interrupt.Scheduler

-- Measure the external charge just after transfer of ownership, at
-- entry to unlink. A failed link leaves the staged bytes with us.
structure Stage where
  named : Bool
  charged : Nat
  released : Nat
  deriving Repr, DecidableEq

def before (published : Bool) (bytes : Nat) : Stage :=
  if published then ⟨true, 0, bytes⟩ else ⟨true, bytes, 0⟩

def unlink (s : Stage) (ok : Bool) : Stage :=
  if s.named && ok then ⟨false, 0, s.released + s.charged⟩ else s

theorem accounting (published : Bool) (bytes : Nat) (attempts : List Bool) :
    let s := attempts.foldl unlink (before published bytes)
    s.named = !attempts.contains true ∧
    s.charged = (if s.named && !published then bytes else 0) ∧
    s.charged + s.released = bytes := by
  have gone (xs : List Bool) :
      xs.foldl unlink ⟨false, 0, bytes⟩ = ⟨false, 0, bytes⟩ := by
    induction xs with
    | nil => rfl
    | cons _ _ ih => exact ih
  induction attempts with
  | nil => cases published <;> simp [before]
  | cons ok xs ih =>
    cases ok
    · simpa [unlink] using ih
    · cases published <;> simp [before, unlink, gone]

-- The first discard reports its result. Drop retries a remaining
-- name before the worker sends that receipt to the waiter.
inductive Plan | clean | retry | retain | dropRetry | dropRetain
  deriving Repr, DecidableEq

def Plan.atDrop (p : Plan) := p == .dropRetry || p == .dropRetain
def Plan.failure (p : Plan) := p != .clean
def Plan.retryOK (p : Plan) := p == .retry || p == .dropRetry
def Plan.paused (p : Plan) (published : Bool) (bytes : Nat) :=
  let s := before published bytes
  if p.atDrop then unlink s (!p.failure) else s
def Plan.final (p : Plan) (published : Bool) (bytes : Nat) :=
  unlink (unlink (before published bytes) (!p.failure)) p.retryOK

theorem at_pause (p : Plan) (published : Bool) (bytes : Nat) :
    p.paused published bytes = before published bytes := by cases p <;> cases published <;> rfl

theorem settlement (p : Plan) (published : Bool) (bytes : Nat) :
    let s := p.final published bytes
    s.named = (p.failure && !p.retryOK) ∧
    s.charged = (if s.named && !published then bytes else 0) ∧
    s.charged + s.released = bytes := by
  cases p <;> cases published <;>
    simp [Plan.final, Plan.failure, Plan.retryOK, before, unlink]

structure Trial where
  plan : Plan
  cancel : Bool
  late : Bool
  occupied : Bool
  complete : Bool
  commit : Bool
  deriving Repr, DecidableEq

-- The hard link has already been attempted. The caller sees the
-- same receipt protocol as a direct install that passed admission.
def Trial.waiter (t : Trial) : Receipt.Trial :=
  ⟨.install, t.cancel, t.late, t.occupied, t.complete, t.commit⟩

def Trial.errors (t : Trial) : List String :=
  if t.late then ["report.archive.install_unconfirmed"]
  else (if t.occupied then ["report.archive.save_failed"] else []) ++
    (if t.plan.failure then ["report.archive.cleanup_failed"] else [])

def Trial.printed (t : Trial) := if t.waiter.closeExpired then [] else t.errors

theorem published_at_cutoff (t : Trial) (late : t.late = true) :
    t.waiter.returned = .unconfirmed t.cancel ∧
    t.waiter.installed = !t.occupied ∧
    t.errors = ["report.archive.install_unconfirmed"] := by
  have h := Receipt.late_install t.waiter late rfl
  exact ⟨h.1, h.2.1, by simp [Trial.errors, late]⟩

-- Even observing the cleanup warning and the worker receipt does
-- not tell a caller whether the retry removed the private name.
theorem indistinguishable (t : Trial) (bytes : Nat) :
    let a := { t with plan := Plan.retry }
    let b := { t with plan := Plan.retain }
    a.waiter = b.waiter ∧ a.errors = b.errors ∧ a.printed = b.printed ∧
    (a.plan.final (!t.occupied) bytes).named = false ∧
    (b.plan.final (!t.occupied) bytes).named = true := by
  cases t with
  | mk p cancel late occupied complete commit =>
    cases occupied <;> exact ⟨rfl, rfl, rfl, rfl, rfl⟩

-- A failed first unlink preceding a retry leaves the same visible state.
-- A retained unpublished name is a failed stage awaiting discard.
open ReportExport in
def project (complete occupied retained late cancel : Bool) : Option Receipts.Run := do
  let ready ← Receipts.advance {} [.start (!complete), .finishRun, .reserve false, .settle true,
    .close, .beginSync, .finishSync true, .beginRead, .finishRead true, .beginInstall]
  let s ← if occupied then Receipts.advance ready [.compete] else some ready
  let linked ← Receipts.advance s [.finishInstall true true]
  let paused ← if occupied then Receipts.advance linked [.cancel] else some linked
  let waiting ← if late then Receipts.advance paused [.stopDuringCleanup cancel] else some paused
  let settled ← if !occupied then Receipts.advance waiting [.settleAlias (!retained)]
    else if retained then some waiting else Receipts.advance waiting [.discard]
  if late then return ⟨paused, waiting, settled⟩
  let done ← Receipts.advance settled [.finishCommand]
  return ⟨paused, done, done⟩

def matchesStage (s : ReportExport.State) (published : Bool) (stage : Stage) : Bool :=
  ReportExport.safe s && s.budget.staged == stage.charged && s.budget.pending == 0 &&
  s.budget.published == (if published then 1 else 0) &&
  (s.output.result == .saved) == published &&
  (s.output.temporary || s.alias != .absent) == stage.named

open ReportExport in
def agrees (t : Trial) : Bool :=
  let published := t.waiter.installed
  let pause := t.plan.paused published 1
  let done := t.plan.final published 1
  (project t.complete t.occupied done.named t.late t.cancel).any fun run =>
    let a := run.paused
    let b := run.returned
    let c := run.settled
    matchesStage a published pause && matchesStage b published (if t.late then pause else done) &&
    matchesStage c published done && a.output.destination == b.output.destination &&
    b.output.destination == c.output.destination &&
    b.unconfirmed.isSome == t.late && b.unconfirmed == c.unconfirmed &&
    Receipts.waiter b t.cancel == some t.waiter.returned &&
    Receipts.shell t.waiter b == t.waiter.shellExit &&
    Receipts.shell t.waiter c == t.waiter.shellExit &&
    c.alias == (if published && done.named then .retained else .absent) &&
    Audit.exporting.terminal c == (published || !done.named)

end HoiminOracle.ReportCleanup
