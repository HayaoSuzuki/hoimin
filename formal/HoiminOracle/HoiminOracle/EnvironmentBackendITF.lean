import HoiminOracle.EnvironmentBackendClose
import HoiminOracle.EnvironmentOrphanITF

namespace HoiminOracle.EnvironmentDisposal.Orphan.Backend.ITF

open Lean (Json toJson)
open Batch ProcessCloseCutoff TransitionTrace

private inductive Phase where
  | free | queued | running
  deriving DecidableEq

private structure Replay where
  registry : Orphan.ITF.Replay := {}
  phase : Phase := .free
  waiting : Bool := false
  late : Bool := false
  attempts : Nat := 0
  done : Nat := 0
  misses : Nat := 0

private inductive Op where
  | registry (op : Orphan.ITF.Op)
  | queue | begin | expire | release | miss
  deriving DecidableEq, Repr

private def walked (p : Replay) : Bool :=
  p.registry.s.retry.pool.owner != .absent &&
    (advance p.registry.s (.normal (.batch (.submit true)))).isNone

private def child (p : Replay) (op : Orphan.ITF.Op) : Option Replay := do
  let registry ← Orphan.ITF.move p.registry op
  let q := { p with registry }
  match op with
  | .acquire =>
    guard (!busy p.registry.s.retry.pool && p.attempts < 2)
    return { q with late := false }
  | .submit => guard (!p.late); return q
  | .leave =>
    guard (walked p)
    return { q with waiting := false, phase := if p.phase == .queued then .free else p.phase }
  | .cutoff _ => return { q with late := true }
  | _ => return q

-- Collapse all reads strictly before the shared deadline to 0 and
-- expiry (including equality) to 1. Keep the independent permit model.
private def move (p : Replay) (op : Op) : Option Replay := do
  let s := p.registry.s.retry
  let permit := tryClose (p.phase != .free) p.late.toNat 1
  match op with
  | .registry x => child p x
  | .queue =>
    guard (walked p && !busy s.pool && permit.2)
    return { p with phase := .queued, waiting := true }
  | .begin =>
    guard (p.phase == .queued)
    let a : Attempt := ⟨0, p.late.toNat, 1, p.waiting, ⟨!s.lostReap, !s.lostOutput⟩⟩
    guard ((report a).2 == .closed)
    return { p with phase := .running, attempts := p.attempts + 1 }
  | .expire =>
    guard (walked p && !p.late)
    return { p with late := true }
  | .release =>
    guard (p.phase == .running)
    let q ← if p.waiting then child p .leave else some p
    return { q with phase := .free, done := p.done + 1 }
  | .miss =>
    guard (p.phase == .running && !p.waiting && !busy s.pool && !p.late && !permit.2)
    let q ← child p .leave
    return { q with misses := p.misses + 1 }

private def next (p : Replay) (op : Op) : Option Replay := do
  let q ← move p op
  if q.phase != .free || q.attempts > 0 then
    let s := q.registry.s.retry
    guard (!busy s.pool && (!Retry.intact s || !pending s.pool))
  return q

private def row (index : Nat) (p : Replay) : Json :=
  let label := match p.phase with
    | .free => "Free" | .queued => "Queued" | .running => "Running"
  let fields := Json.mkObj [("phase", tag label), ("waiting", toJson p.waiting),
    ("expired", toJson p.late), ("attempts", number p.attempts), ("done", number p.done),
    ("misses", number p.misses)]
  (Orphan.ITF.row index p.registry).setObjVal! "b" fields

private def trace : EnvironmentTrace Replay Op :=
  { start := {}, advance := next, row
    commands := Orphan.ITF.choices.map Op.registry ++ [.queue, .begin, .expire, .release, .miss] }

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

def sensitivity : Bool :=
  (trace.detects entryLoss 1 fun _ op p =>
    if op == .registry .leave && p.attempts == 1 then some { p with phase := .free } else none) &&
  (trace.detects joinLoss 1 fun _ op p =>
    if op == .miss then some { p with attempts := p.attempts + 1 } else none) &&
  (trace.detects entryControl 2 fun _ op p =>
    if op == .queue then some { p with waiting := false } else none) &&
  (trace.detects joinControl 2 fun _ op p =>
    if op == .release then some { p with done := 0 } else none) &&
  (trace.detects cutoff 1 fun _ op p =>
    if op == .registry (.cutoff 0) then some { p with late := false } else none) &&
  trace.detects cutoff 1 fun _ op p =>
    if op == .registry (.cutoff 1) then some { p with phase := .queued, waiting := true } else none

def check (dir : System.FilePath) : IO UInt32 :=
  trace.check dir "environment_backend" [
    ("entryLossStep_0", entryLoss), ("joinLossStep_0", joinLoss),
    ("entryControlStep_0", entryControl), ("joinControlStep_0", joinControl),
    ("cutoffStep_0", cutoff)] 20 ["s", "b"]

end HoiminOracle.EnvironmentDisposal.Orphan.Backend.ITF
