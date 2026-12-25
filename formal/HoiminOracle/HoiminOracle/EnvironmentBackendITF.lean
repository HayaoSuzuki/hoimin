import HoiminOracle.EnvironmentBackendPermit
import HoiminOracle.EnvironmentOrphanITF

namespace HoiminOracle.EnvironmentDisposal.Orphan.Backend.ITF

open Lean (Json toJson)
open Batch ProcessCloseCutoff TransitionTrace

private structure Replay where
  registry : Orphan.ITF.Replay := {}
  job : Permit.Ledger := {}
  waiting : Bool := false
  late : Bool := false
  misses : Nat := 0

private inductive Op where
  | registry (op : Orphan.ITF.Op)
  | queue | begin | expire | release | miss | discard
  deriving DecidableEq, Repr

private def walked (p : Replay) : Bool :=
  p.registry.s.retry.pool.owner != .absent &&
    (advance p.registry.s (.normal (.batch (.submit true)))).isNone

private def child (p : Replay) (op : Orphan.ITF.Op) : Option Replay := do
  let registry ← Orphan.ITF.move p.registry op
  let q := { p with registry }
  match op with
  | .acquire =>
    guard (!busy p.registry.s.retry.pool && p.job.attempts < 2)
    return { q with late := false }
  | .submit => guard (!p.late); return q
  | .leave =>
    guard (walked p)
    let job ← if p.job.phase == .queued then Permit.step p.job .cancel else some p.job
    return { q with waiting := false, job }
  | .cutoff _ => return { q with late := true }
  | _ => return q

-- Collapse all reads strictly before the shared deadline to 0 and
-- expiry (including equality) to 1. Keep the independent permit model.
private def move (p : Replay) (op : Op) : Option Replay := do
  let s := p.registry.s.retry
  let permit := tryClose (p.job.phase != .free) p.late.toNat 1
  match op with
  | .registry x => child p x
  | .queue =>
    guard (walked p && !busy s.pool && permit.2)
    let job ← Permit.step p.job .queue
    return { p with job, waiting := true }
  | .discard =>
    let job ← Permit.step p.job .discard
    return { p with job }
  | .begin =>
    let a : Attempt := ⟨0, p.late.toNat, 1, p.waiting, ⟨!s.lostReap, !s.lostOutput⟩⟩
    guard ((report a).2 == .closed)
    let job ← Permit.step p.job .begin
    return { p with job }
  | .expire =>
    guard (walked p && !p.late)
    return { p with late := true }
  | .release =>
    let job ← Permit.step p.job .finish
    let q ← if p.waiting then child p .leave else some p
    return { q with job }
  | .miss =>
    guard (!p.waiting && !busy s.pool && !p.late && !permit.2)
    let job ← Permit.step p.job .miss
    let q ← child p .leave
    return { q with job, misses := p.misses + 1 }

private def next (p : Replay) (op : Op) : Option Replay := do
  let q ← move p op
  if q.job.phase != .free || q.job.attempts > 0 then
    let s := q.registry.s.retry
    guard (!busy s.pool && (!Retry.intact s || !pending s.pool))
  return q

private def row (index : Nat) (p : Replay) : Json :=
  let label := match p.job.phase with
    | .free => "Free" | .queued => "Queued" | .cancelled => "Cancelled" | .running => "Running"
  let fields := Json.mkObj [("phase", tag label), ("waiting", toJson p.waiting),
    ("expired", toJson p.late), ("submissions", number p.job.submissions),
    ("discards", number p.job.discards), ("attempts", number p.job.attempts), ("done", number p.job.done),
    ("misses", number p.misses)]
  (Orphan.ITF.row index p.registry).setObjVal! "b" fields

private def trace : EnvironmentTrace Replay Op :=
  { start := {}, advance := next, row
    commands := Orphan.ITF.choices.map Op.registry ++
      [.queue, .begin, .expire, .release, .miss, .discard] }

private def close : List Op :=
  [.queue, .begin, .registry .leave, .registry .acquire, .miss, .release,
    .registry .acquire, .queue, .begin, .release]

private def plan (ops : List Orphan.ITF.Op) := ops.map Op.registry ++ close
private def entry : List Orphan.ITF.Op := [.submit, .leave, .cutoff 1]
private def join : List Orphan.ITF.Op := [.submit, .leave, .launch 0, .cutoff 1]
private def retry : List Orphan.ITF.Op := [.acquire, .submit, .launch 1, .finish 1 true]
private def both : List Orphan.ITF.Op :=
  [.acquire, .submit, .launch 0, .finish 0 true, .launch 1, .finish 1 true]
private def entryLoss := plan (entry ++ [.lose 0] ++ retry)
private def joinLoss := plan (join ++ [.lose 0, .acquire])
private def entryControl := plan (entry ++ [.cutoff 0] ++ both)
private def joinControl := plan (join ++ [.finish 0 true] ++ retry)
private def cutoff := plan ([.submit, .cutoff 0, .cutoff 1, .leave] ++ both)

private def waitingClose : List Op :=
  (join ++ [.lose 0, .acquire] : List Orphan.ITF.Op).map Op.registry ++ [.queue]
private def missed : List Op :=
  [.registry .leave, .registry .acquire, .miss, .discard, .registry .acquire, .queue, .begin, .release]
private def another : List Op := [.registry .acquire, .queue, .begin, .release]
private def cancelClose := waitingClose ++ missed ++ another
private def expiryClose := waitingClose ++ [.expire] ++ missed ++ another
private def freedClose := waitingClose ++
  [.registry .leave, .registry .acquire, .discard, .queue, .begin, .release] ++ another

def sensitivity : Bool :=
  (trace.detects entryLoss 1 fun _ op p =>
    if op == .registry .leave && p.job.attempts == 1 then
      some { p with job := { p.job with phase := .free } } else none) &&
  (trace.detects joinLoss 1 fun _ op p =>
    if op == .miss then
      some { p with job := { p.job with attempts := p.job.attempts + 1 } } else none) &&
  (trace.detects entryControl 2 fun _ op p =>
    if op == .queue then some { p with waiting := false } else none) &&
  (trace.detects joinControl 2 fun _ op p =>
    if op == .release then some { p with job := { p.job with done := 0 } } else none) &&
  (trace.detects cutoff 1 fun _ op p =>
    if op == .registry (.cutoff 0) then some { p with late := false } else none) &&
  (trace.detects cutoff 1 fun _ op p =>
    if op == .registry (.cutoff 1) then
      some { p with job := { p.job with phase := .queued }, waiting := true } else none) &&
  (trace.detects cancelClose 1 fun _ op p =>
    if op == .registry .leave && p.job.phase == .cancelled then
      some { p with job := { p.job with phase := .free } } else none) &&
  (trace.detects expiryClose 1 fun _ op p =>
    if op == .miss then some { p with misses := 0 } else none) &&
  trace.detects freedClose 1 fun _ op p =>
    if op == .discard then some { p with job := { p.job with discards := 0 } } else none

def check (dir : System.FilePath) : IO UInt32 :=
  trace.check dir "environment_backend" [
    ("entryLossStep_0", entryLoss), ("joinLossStep_0", joinLoss),
    ("entryControlStep_0", entryControl), ("joinControlStep_0", joinControl),
    ("cutoffStep_0", cutoff), ("cancelCloseStep_0", cancelClose),
    ("expiryCloseStep_0", expiryClose), ("freedCloseStep_0", freedClose)] 20 ["s", "b"]

end HoiminOracle.EnvironmentDisposal.Orphan.Backend.ITF
