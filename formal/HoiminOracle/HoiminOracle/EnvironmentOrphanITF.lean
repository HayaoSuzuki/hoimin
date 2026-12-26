import HoiminOracle.EnvironmentOrphanSettlement
import HoiminOracle.EnvironmentTrace

namespace HoiminOracle.EnvironmentDisposal.Orphan.ITF

open Lean (Json toJson)
open TransitionTrace EnvironmentHandoff

structure Replay where
  s : Model 2 := { retry := { pool := start 2 } }
  cutoffs : Fin 2 → Nat := fun _ => 0

-- Distinguish loss at entry from loss after reap. In the latter case
-- dropping the output guard records a permanent failure before the
-- activity counter falls. Combine those changes in the sampled rows.
inductive Op where
  | acquire | submit | leave
  | cutoff (i : Fin 2) | reject (i : Fin 2) | launch (i : Fin 2)
  | finish (i : Fin 2) (ok : Bool) | lose (i : Fin 2)
  deriving DecidableEq, Repr

private def actions (s : Model 2) : Op → List (Event 2)
  | .acquire => [.normal (.batch .acquire)]
  | .leave => [.normal (.batch .leave)]
  | .submit => [.normal (.batch (.submit true))]
  | .cutoff i => [.normal (.batch (.cutoff i))]
  | .reject i => [.normal (.batch (.reject i))]
  | .launch i => [.normal (.batch (.launch i))]
  | .finish i ok => [.normal (.batch (.finish i ⟨.exit (if ok then 0 else 75), true⟩))]
  | .lose i =>
    let launched := s.retry.pool.slots i == .running
    let dropGuard := launched && !s.retry.lostOutput
    (if dropGuard then [.normal .loseOutput] else []) ++ [.disappear i launched]

def move (p : Replay) (op : Op) : Option Replay := do
  let s ← play p.s (actions p.s op)
  return ⟨s, fun i => p.cutoffs i + (if op == .cutoff i then 1 else 0)⟩

-- Only the standalone orphan model elides acquisitions that cannot
-- grant work. A backend observer can also acquire just to close.
private def next (p : Replay) (op : Op) : Option Replay := do
  let q ← move p op
  match op with
  | .acquire => guard ((advance q.s (.normal (.batch (.submit true)))).isSome)
  | .leave => guard (p.s.retry.pool.owner == .spent)
  | _ => pure ()
  return q

private def owner : Batch.Owner → String
  | .ready => "Ready" | .spent => "Spent" | .absent => "Absent"

private def label : Option Issue → String
  | none => "Clean"
  | some .deferred => "Deferred"
  | some .awaitingReceipt => "Awaiting"
  | some .preSpawnFailure => "Rejected"
  | some (.failed 75) => "Failed"
  | _ => "Invalid"

private def slot (p : Replay) (i : Fin 2) : Json :=
  let s := p.s.retry.pool.slots i
  let active := s == .registered || s == .running
  Json.mkObj [("issue", tag (label (issue p.s i))), ("active", toJson active),
    ("registered", number (p.cutoffs i + Batch.held s)), ("starts", number (started s)),
    ("cutoffs", number (p.cutoffs i))]

def row (index : Nat) (p : Replay) : Json :=
  let slots := (List.finRange 2).map fun i => [number i.val, slot p i]
  let fields := Json.mkObj [
    ("lostOutput", toJson p.s.retry.lostOutput), ("owner", tag (owner p.s.retry.pool.owner)),
    ("index", number index), ("slots", Json.mkObj [("#map", toJson slots)])]
  Json.mkObj [("#meta", Json.mkObj [("index", toJson index)]), ("s", fields)]

def choices : List Op :=
  [.acquire, .leave, .submit] ++ (List.finRange 2).flatMap fun i =>
    [.cutoff i, .reject i, .launch i, .finish i true, .finish i false, .lose i]

private def trace : EnvironmentTrace Replay Op :=
  { start := {}, commands := choices, advance := next, row }

private def entry : List Op := [.submit, .leave, .cutoff 1]
private def join : List Op := [.submit, .leave, .launch 0, .cutoff 1]
private def retry : List Op := [.acquire, .submit, .launch 1, .finish 1 true, .leave]
private def entryLoss := entry ++ [.lose 0] ++ retry
private def joinLoss := join ++ [.lose 0]
private def entryControl := entry ++ [.cutoff 0, .acquire, .submit,
  .launch 0, .finish 0 true, .launch 1, .finish 1 true, .leave]
private def joinControl := join ++ [.finish 0 true] ++ retry

private def replace (p : Replay) (i : Fin 2) (x : State) : Replay :=
  let pool := p.s.retry.pool
  { p with s := { p.s with retry := { p.s.retry with
    pool := { pool with slots := fun j => if j == i then x else pool.slots j } } } }

-- A lost task must not publish a fabricated failure. A stale guard,
-- a false launch, a missing output failure or a renewed registration
-- must also be distinguishable from the expected successor.
def sensitivity : Bool :=
  (trace.detects entryLoss 1 fun _ op p =>
    if op == .lose 0 then some { p with s := { p.s with gone := fun _ => false } } else none) &&
  (trace.detects entryLoss 1 fun _ op p =>
    if op == .lose 0 then some (replace p 0 .registered) else none) &&
  (trace.detects entryLoss 1 fun _ op p =>
    if op == .lose 0 then some (replace p 0 .lost) else none) &&
  (trace.detects joinLoss 1 fun _ op p =>
    if op == .lose 0 then some { p with s := { p.s with retry := { p.s.retry with lostOutput := false } } }
    else none) &&
  (trace.detects entryControl 1 fun _ op p =>
    if op == .cutoff 0 then some { p with cutoffs := fun _ => 0 } else none) &&
  trace.detects joinControl 1 fun _ op p =>
    if op == .acquire then some (replace p 0 .registered) else none

def check (dir : System.FilePath) : IO UInt32 :=
  trace.check dir "environment_orphan" [
    ("entryLossStep_0", entryLoss), ("joinLossStep_0", joinLoss),
    ("entryControlStep_0", entryControl), ("joinControlStep_0", joinControl)] 11

end HoiminOracle.EnvironmentDisposal.Orphan.ITF
