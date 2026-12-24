import HoiminOracle.EnvironmentDisposalBatch
import HoiminOracle.EnvironmentTrace

namespace HoiminOracle.EnvironmentDisposal.Batch.ITF

open Lean (Json toJson)
open TransitionTrace

private structure Snapshot where
  pool : Registry 2 := {}
  cutoffs : Fin 2 → Nat := fun _ => 0
  detached : Bool := false
  observed : Bool := false

private def failed : Outcome := ⟨.exit 75, true⟩

-- Quint distinguishes five post-launch observations. An incomplete
-- receipt retains only its output class in this projection.
private def commands : List (Command 2) :=
  [.acquire, .reap, .drain, .leave, .observe, .submit true] ++
  ([0, 1] : List (Fin 2)).flatMap fun i =>
    [.cutoff i, .launch i, .finish i ⟨.exit 0, true⟩, .finish i failed,
     .loseReceipt i, .finish i ⟨.timeout, true⟩, .finish i ⟨.exit 75, false⟩]

private def advance (s : Snapshot) (c : Command 2) : Option Snapshot := do
  -- Once observed is sticky, an idle observation and leaving the lock
  -- have identical rows and successor states. Use leave for both.
  guard (!(s.observed && c == .observe))
  let pool ← next s.pool c
  return {
    pool
    cutoffs := fun i => s.cutoffs i + if c == .cutoff i then 1 else 0
    detached := s.detached || (c == .leave && busy s.pool)
    observed := s.observed || c == .observe }

private def phase : State → String
  | .owed => "Owed"
  | .registered => "Registered"
  | .running => "Running"
  | .lost => "Unknown"
  | .terminal ⟨_, false⟩ => "Incomplete"
  | .terminal ⟨.exit 0, true⟩ => "Removed"
  | .terminal ⟨.exit _, true⟩ => "Failed"
  | .terminal ⟨.timeout, true⟩ => "TimedOut"
  | .terminal _ => "Unknown"

private def slot (s : Snapshot) (i : Fin 2) : Json :=
  let x := s.pool.slots i
  let total := s.cutoffs i + held x
  let error := started x == 1 && x != .running && (observe x).isSome
  Json.mkObj [("phase", tag (phase x)), ("registrations", number total),
    ("launches", number (started x)), ("failed", toJson error)]

private def row (index : Nat) (s : Snapshot) : Json :=
  let p := s.pool
  let slots := Json.mkObj [("#map", toJson [[number 0, slot s 0], [number 1, slot s 1]])]
  let fields := Json.mkObj [
    ("sealed", toJson p.sealed), ("reaped", toJson p.reaped), ("drained", toJson p.drained),
    ("owner", toJson (p.owner != .absent)), ("batches", number (if p.owner == .spent then 1 else 0)),
    ("slots", slots), ("unsafe", toJson false), ("detached", toJson s.detached),
    ("observed", toJson s.observed), ("expired", toJson (s.cutoffs 0 + s.cutoffs 1 != 0))]
  Json.mkObj [("#meta", Json.mkObj [("index", toJson index)]), ("s", fields)]

private def trace : EnvironmentTrace Snapshot (Command 2) :=
  { start := {}, commands, advance, row }

private def partialRetry : List (Command 2) :=
  [.acquire, .reap, .drain, .submit true, .launch 1, .finish 1 failed, .cutoff 0, .leave,
   .acquire, .submit true, .leave, .launch 0, .finish 0 ⟨.exit 0, true⟩, .acquire, .observe]

def sensitivity : Bool :=
  trace.detects partialRetry 4 fun s c t =>
    match c with
    | .cutoff _ => some { t with pool := { t.pool with owner := .ready } }
    | .submit _ =>
      if s.cutoffs 0 == 0 then none
      else some { t with pool := { t.pool with slots := fun _ => .registered } }
    | .leave => if busy s.pool then some { t with detached := false } else none
    | .observe => some { t with cutoffs := fun _ => 0 }
    | _ => none

def check (dir : System.FilePath) : IO UInt32 :=
  trace.check dir "environment_disposal" "partialRetryStep_0" partialRetry partialRetry.length

end HoiminOracle.EnvironmentDisposal.Batch.ITF
