import HoiminOracle.ReportExportReceipts

namespace HoiminOracle.ReportCleanup

open WorkerSettlement.Recovery.Interrupt.Scheduler

-- Measure the external charge before private cleanup. A failed
-- installation leaves the staged bytes with us.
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

-- A directory removal consumes the handle before the call. Drop can
-- retry a failed unlink, but cannot repeat a failed directory removal.
inductive Fault | ok | file | directory
  deriving Repr, DecidableEq

structure Workspace where
  stage : Stage
  directory : Bool := true
  handle : Bool := true
  calls : Nat := 0
  deriving Repr, DecidableEq

def Workspace.afterFile (w : Workspace) (ok : Bool) : Workspace :=
  { w with stage := unlink w.stage ok }

def Workspace.takeHandle (w : Workspace) : Workspace :=
  { w with handle := false, calls := w.calls + 1 }

def Workspace.discard (w : Workspace) (unlinkOK empty : Bool) : Workspace × Fault :=
  let next := w.afterFile unlinkOK
  if next.stage.named then (next, .file)
  else if next.handle then
    ({ next.takeHandle with directory := !empty },
      if empty then .ok else .directory)
  else (next, .ok)

theorem spent (w : Workspace) (ok : Bool) (failed : (w.discard ok false).2 = .directory)
    (later : List (Bool × Bool)) :
    let left := (w.discard ok false).1
    left.directory = true ∧ left.stage.named = false ∧ left.calls = w.calls + 1 ∧
      later.foldl (fun s attempt => (s.discard attempt.1 attempt.2).1) left = left := by
  have stable (s : Workspace) (gone : s.stage.named = false) (closed : s.handle = false) :
      later.foldl (fun t a => (t.discard a.1 a.2).1) s = s := by
    induction later with
    | nil => rfl
    | cons a xs ih =>
      have id : (s.discard a.1 a.2).1 = s := by
        rcases s with ⟨stage, dir, handle, calls⟩
        simp_all [Workspace.discard, Workspace.afterFile, Workspace.takeHandle, unlink]
      rw [List.foldl_cons, id]
      exact ih
  let left := (w.discard ok false).1
  have facts : left.directory = true ∧ left.stage.named = false ∧
      left.calls = w.calls + 1 ∧ left.handle = false := by
    cases named : (unlink w.stage ok).named <;> cases handle : w.handle <;>
      simp [left, Workspace.discard, Workspace.afterFile, Workspace.takeHandle,
        named, handle] at failed ⊢
  exact ⟨facts.1, facts.2.1, facts.2.2.1, stable left facts.2.1 facts.2.2.2⟩

inductive Route | rename | link | retry
  deriving Repr, DecidableEq

inductive Plan | clean | retry | retain | dropRetry | dropRetain
  | directory (route : Route) (blocked : Bool)
  deriving Repr, DecidableEq

def Plan.removing : Plan → Bool
  | .directory .. => true
  | _ => false

def Plan.blocked : Plan → Bool
  | .directory _ b => b
  | _ => false

def Plan.direct : Plan → Bool
  | .directory .rename _ => true
  | _ => false

def Plan.unlinkFails : Plan → Bool
  | .directory .retry _ => true
  | .directory .. | .clean => false
  | _ => true

def Plan.retryOK : Plan → Bool
  | .retry | .dropRetry | .directory .retry _ => true
  | _ => false

def Plan.start (p : Plan) (published : Bool) (bytes : Nat) : Workspace :=
  { stage := { before published bytes with named := !(p.direct && published) } }

def Plan.first (p : Plan) (published : Bool) (bytes : Nat) :=
  (p.start published bytes).discard (!p.unlinkFails) (!p.blocked)

def Plan.finish (p : Plan) (published : Bool) (bytes : Nat) :=
  ((p.first published bytes).1.discard p.retryOK (!p.blocked)).1

def Plan.error (p : Plan) : Fault :=
  if p.unlinkFails then .file else if p.blocked then .directory else .ok
def Plan.failure (p : Plan) := p.error != .ok

def Plan.final (p : Plan) (published : Bool) (bytes : Nat) :=
  (p.finish published bytes).stage

-- Observe the worker after the handle has been taken but before the
-- directory operation answers. At this point its result is unknown.
def Plan.pendingRemoval (p : Plan) (published : Bool) (bytes : Nat) :=
  let w := if p.unlinkFails then (p.first published bytes).1 else p.start published bytes
  (w.afterFile true).takeHandle

theorem directory_wait (route : Route) (blocked published : Bool) (bytes : Nat) :
    let p := Plan.directory route blocked
    let pending := p.pendingRemoval published bytes
    pending = ⟨⟨false, 0, bytes⟩, true, false, 1⟩ ∧
    p.finish published bytes = { pending with directory := blocked } := by
  cases route <;> cases published <;> cases blocked <;>
    simp [Plan.pendingRemoval, Plan.start, Plan.first, Plan.finish, Plan.blocked,
      Plan.unlinkFails, Plan.direct, Plan.retryOK, Workspace.discard, Workspace.afterFile,
      Workspace.takeHandle, before, unlink]

def Plan.paused (p : Plan) (published : Bool) (bytes : Nat) :=
  if p.removing then (p.pendingRemoval published bytes).stage
  else if p == .dropRetry || p == .dropRetain then (p.first published bytes).1.stage
  else (p.start published bytes).stage

theorem settlement (p : Plan) (published : Bool) (bytes : Nat) :
    let s := p.final published bytes
    s.named = (p.unlinkFails && !p.retryOK) ∧
    s.charged = (if s.named && !published then bytes else 0) ∧
    s.charged + s.released = bytes := by
  cases p <;> cases published <;> (try rename_i route blocked; cases route <;> cases blocked)
  all_goals simp [Plan.final, Plan.finish, Plan.first, Plan.start, Workspace.discard,
    Workspace.afterFile, Workspace.takeHandle, Plan.direct, Plan.unlinkFails,
    Plan.retryOK, Plan.blocked, before, unlink]

theorem cleanup (p : Plan) (published : Bool) (bytes : Nat) :
    let w := p.finish published bytes
    (p.first published bytes).2 = p.error ∧
    (p.error == .file) = p.unlinkFails ∧
    w.directory = (w.stage.named || p.blocked) ∧
    w.calls = (if w.stage.named then 0 else 1) ∧
    p.paused published bytes =
      (if p.removing then ⟨false, 0, bytes⟩ else before published bytes) := by
  cases p <;> cases published <;> (try rename_i route blocked; cases route <;> cases blocked)
  all_goals simp [Plan.finish, Plan.first, Plan.start, Plan.error, Plan.paused,
    Plan.removing, Plan.pendingRemoval, Workspace.discard, Workspace.afterFile,
    Workspace.takeHandle, Plan.direct, Plan.unlinkFails, Plan.retryOK,
    Plan.blocked, before, unlink]

structure Trial where
  plan : Plan
  cancel : Bool
  late : Bool
  occupied : Bool
  complete : Bool
  commit : Bool
  deriving Repr, DecidableEq

-- A rename or hard link has already been attempted. The caller sees the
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

def Trial.observation (t : Trial) := (t.waiter.observation, t.errors, t.printed)

def Trial.worker (t : Trial) := (t.waiter.installed, t.plan.failure)

-- Looking at the destination would resolve publication. Even adding
-- both diagnostic streams to the caller result cannot resolve a cutoff.
theorem publication_known (t : Trial) :
    (∀ u : Trial, u.observation = t.observation → u.waiter.installed = t.waiter.installed) ↔
      t.late = false := by
  constructor
  · intro known
    cases h : t.late with
    | false => rfl
    | true =>
      let u := { t with occupied := !t.occupied }
      have same : u.observation = t.observation := by
        simp [Trial.observation, Trial.errors, Trial.printed, u, Receipt.Trial.observation,
          Trial.waiter, Receipt.Trial.shellExit, Receipt.Trial.closeExpired,
          Receipt.Trial.stored, Receipt.Trial.returned, h]
      have eq := known u same
      simp [u, Trial.waiter, Receipt.Trial.installed] at eq
  · intro early u eq
    apply (Receipt.confirmed_iff_known t.waiter).mp _ u.waiter (congrArg Prod.fst eq)
    simp [Trial.waiter, Receipt.Trial.returned, Receipt.Trial.receipt, early]
    split <;> first | rfl | split <;> rfl

-- Even observing the cleanup warning and the worker receipt does
-- not tell a caller whether the retry removed the private name.
theorem indistinguishable (t : Trial) (bytes : Nat) :
    let a := { t with plan := Plan.retry }
    let b := { t with plan := Plan.retain }
    a.observation = b.observation ∧ a.worker = b.worker ∧
    (a.plan.final (!t.occupied) bytes).named = false ∧
    (b.plan.final (!t.occupied) bytes).named = true := by
  cases t with
  | mk p cancel late occupied complete commit =>
    cases occupied <;> exact ⟨rfl, rfl, rfl, rfl⟩

theorem private_name_known (t : Trial) (bytes : Nat) :
    let named := fun u : Trial => (u.plan.final u.waiter.installed bytes).named
    (∀ u : Trial, u.observation = t.observation → u.worker = t.worker → named u = named t) ↔
      t.plan.failure = false := by
  intro named
  constructor
  · intro known
    cases h : t.plan.failure with
    | false => rfl
    | true =>
      have same (p : Plan) (failed : p.failure = true) :
          named { t with plan := p } = named t := by
        apply known
        · simp [Trial.observation, Trial.errors, Trial.printed, Trial.waiter, failed, h]
        · simp [Trial.worker, Trial.waiter, failed, h]
      have eq := (same .retry rfl).trans (same .retain rfl).symm
      have a := (settlement .retry t.waiter.installed bytes).1
      have b := (settlement .retain t.waiter.installed bytes).1
      exact b.symm.trans (eq.symm.trans a)
  · have removed (u : Trial) (h : u.plan.failure = false) : named u = false := by
      have k := settlement u.plan u.waiter.installed bytes
      have noFault : u.plan.error = .ok := by simpa [Plan.failure] using h
      have file := (cleanup u.plan u.waiter.installed bytes).2.1
      exact k.1.trans (by simp [← file, noFault])
    intro clean u _ worker
    have same : u.plan.failure = t.plan.failure := congrArg Prod.snd worker
    exact (removed u (same.trans clean)).trans (removed t clean).symm

def Plan.residue (p : Plan) (published : Bool) (bytes : Nat) :=
  let w := p.finish published bytes
  (w.stage.named, w.directory)

-- Even a worker receipt that distinguishes the failed operation cannot
-- report the result of Drop after the explicit unlink failed.
theorem residue_known (p : Plan) (published : Bool) (bytes : Nat) :
    (∀ q : Plan, q.error = p.error → q.residue published bytes = p.residue published bytes) ↔
      p.error ≠ .file := by
  have resolved (q : Plan) (ok : q.error ≠ .file) :
      q.residue published bytes = (false, q.error == .directory) := by
    have unlinked : q.unlinkFails = false := by
      rw [← (cleanup q published bytes).2.1]
      simp [ok]
    have gone : (q.finish published bytes).stage.named = false :=
      (settlement q published bytes).1.trans (by simp [unlinked])
    have dir := (cleanup q published bytes).2.2.1
    simp [Plan.residue, gone, dir, Plan.error, unlinked]
    cases q.blocked <;> rfl
  constructor
  · intro known failed
    have eq := (known .retry failed.symm).trans (known (.directory .retry true) failed.symm).symm
    have left := (cleanup .retry published bytes).2.2.1
    have gone := (settlement .retry published bytes).1
    have right := (cleanup (.directory .retry true) published bytes).2.2.1
    have same := congrArg Prod.snd eq
    unfold Plan.final at gone
    simp [Plan.residue, left, right, gone, Plan.blocked, Plan.unlinkFails, Plan.retryOK] at same
  · intro ok q same
    exact (resolved q (same.symm ▸ ok)).trans (by rw [same, resolved p ok])

theorem residue_shape (p : Plan) (published : Bool) (bytes : Nat) :
    let file := p.unlinkFails && !p.retryOK
    p.residue published bytes = (file, file || p.blocked) := by
  have gone := (settlement p published bytes).1
  unfold Plan.final at gone
  simp [Plan.residue, (cleanup p published bytes).2.2.1, gone]

-- Enumerate what can remain after the worker exits, using just the
-- original caller's observations. These observations omit the worker's
-- typed cleanup error and any later inspection of the filesystem.
def Trial.possible (t : Trial) (bytes : Nat) (r : Bool × Bool) : Prop :=
  ∃ u : Trial, u.observation = t.observation ∧ u.plan.residue u.waiter.installed bytes = r

def Trial.clear (t : Trial) :=
  !(t.errors.contains "report.archive.install_unconfirmed" ||
    t.errors.contains "report.archive.cleanup_failed")

theorem clear_iff (t : Trial) :
    t.clear = true ↔ t.late = false ∧ t.plan.failure = false := by
  unfold Trial.clear Trial.errors
  cases t.late <;> cases t.occupied <;> cases t.plan.failure <;> decide

theorem possible_iff (t : Trial) (bytes : Nat) (r : Bool × Bool) :
    t.possible bytes r ↔ (r.1 = true → r.2 = true) ∧ (t.clear = true → r = (false, false)) := by
  have clean (u : Trial) (ok : u.clear = true) :
      u.plan.residue u.waiter.installed bytes = (false, false) := by
    have h := ((clear_iff u).mp ok).2
    have e : u.plan.error = .ok := by simpa [Plan.failure] using h
    have f : u.plan.unlinkFails = false := by
      rw [← (cleanup u.plan false 0).2.1]
      simp [e]
    have d : u.plan.blocked = false := by simpa [Plan.error, f] using e
    simp [residue_shape, f, d]
  constructor
  · rintro ⟨u, eq, rfl⟩
    constructor
    · simp [residue_shape] <;> grind
    · have same : u.errors = t.errors := congrArg (fun x => x.2.1) eq
      exact fun ok => clean u (by simpa only [Trial.clear, same] using ok)
  · rintro ⟨valid, known⟩
    by_cases ok : t.clear = true
    · exact ⟨t, rfl, (clean t ok).trans (known ok).symm⟩
    have witness (p : Plan) (failed : p.failure = true)
        (shape : p.residue t.waiter.installed bytes = r) : t.possible bytes r := by
      refine ⟨{ t with plan := p }, ?_, shape⟩
      have h := mt (clear_iff t).mpr ok
      cases late : t.late
      · have failure : t.plan.failure = true := by simp_all
        simp [Trial.observation, Trial.errors, Trial.printed, Trial.waiter, late, failure, failed]
      · simp [Trial.observation, Trial.errors, Trial.printed, Trial.waiter, late]
    rcases r with ⟨(_ | _), (_ | _)⟩
    · exact witness .retry rfl (residue_shape _ _ _)
    · exact witness (.directory .retry true) rfl (residue_shape _ _ _)
    · exact absurd (valid rfl) Bool.false_ne_true
    · exact witness .retain rfl (residue_shape _ _ _)

-- A failed first unlink preceding a retry leaves the same visible state.
-- A retained unpublished name is a failed stage awaiting discard.
open ReportExport in
def project (plan : Plan) (complete occupied late cancel : Bool) : Option Receipts.Run := do
  let ready ← Receipts.advance {} [.start (!complete), .finishRun, .reserve false, .settle true,
    .close, .beginSync, .finishSync true, .beginRead, .finishRead true, .beginInstall]
  let s ← if occupied then Receipts.advance ready [.compete] else some ready
  let installed ← Receipts.advance s [.finishInstall true (!plan.direct)]
  let after ← if occupied then Receipts.advance installed [.cancel] else some installed
  let settle := fun (a : State) => do
    if occupied then
      if (plan.final false 1).named then return a
      else Receipts.advance a [.discard]
    else if plan.direct then return a
    else Receipts.advance a [.settleAlias (!(plan.final true 1).named)]
  let paused ← if plan.removing then settle after else some after
  let cutoff := if plan.removing then Action.stopDuringRemoval cancel else .stopDuringCleanup cancel
  let waiting ← if late then Receipts.advance paused [cutoff] else some paused
  let settled ← if plan.removing then some waiting else settle waiting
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
  (project t.plan t.complete t.occupied t.late t.cancel).any fun run =>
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
