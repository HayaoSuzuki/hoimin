import HoiminOracle.CandidateDispatchDrain
import HoiminOracle.TransitionTrace

namespace HoiminOracle.CandidateDispatch.Drain.ITF
open Lean (Json toJson)
open TransitionTrace

private def plan : Plan := ⟨.ordered, [3,1]⟩

private structure Replay where
  discovery : State := {}
  scanned : Nat := 0
  queue : Option Queue := none
  reported : List Nat := []
  stops : Nat := 0
  late : Nat := 0
  cancelled : Bool := false
  failed : Bool := false
  failedId : Option Nat := none
  deriving Repr, DecidableEq

private inductive Cmd
  | discover (id : Nat)
  | eof
  | stop (cancel : Bool)
  | fail
  | load
  | ack
  | late (index : Nat)
  deriving Repr, DecidableEq

private def dispatch : Cmd → Json
  | .discover id => tag "Discover" (number id)
  | .eof => tag "EndOfSpool"
  | .stop cancel => tag "Stop" (toJson cancel)
  | .fail => tag "FailRead"
  | .load => tag "LoadBody"
  | .ack => tag "Ack"
  | .late n => tag "Late" (number n)

private def scan (r : Replay) (e : Event) : Option Replay := do
  guard r.queue.isNone
  let c ← step plan r.discovery e
  guard (c.result == .accepted)
  return { r with discovery := c.state, scanned := r.scanned + (supplied e).length }

private def drain (r : Replay) (e : Input) : Option Replay := do
  let initial := Queue.ready (handoff plan r.discovery)
  -- A failed sequential read has no current selected ID to skip.
  if r.queue.isNone && r.discovery.phase == .scanning then
    guard (e == .stop || e == .failRead)
    return { r with queue := some initial }
  if r.queue.isNone then guard (e == .stop || e == .failRead)
  let m ← advance (r.queue.getD initial) e
  return { r with
    queue := some m.queue
    reported := r.reported ++ m.reported
    failedId := m.skipped.head? <|> r.failedId }

private def move (r : Replay) : Cmd → Option Replay
  | .discover id => if r.scanned < 4 then scan r (.supply id) else none
  | .eof => scan r .eof
  | .stop cancel => do
    guard (r.stops < 2)
    let next ← drain r .stop
    return { next with stops := r.stops + 1, cancelled := r.cancelled || cancel }
  | .fail => do
    guard (!r.failed)
    let next ← drain r .failRead
    return { next with failed := true }
  | .load => drain r .load
  | .ack => drain r .ack
  | .late n => do
    guard (n == r.late && n < r.stops)
    return { r with late := n + 1 }

private def phase (r : Replay) : String × List Nat :=
  match r.queue with
  | none => if r.discovery.phase == .scanning then ("Scanning", [])
    else ("Indexed", handoff plan r.discovery)
  | some (.ready []) => (if r.failed then "FailureDiagnostic" else "VerifyPending", [])
  | some (.ready ids) => ("Loading", ids)
  | some (.starting id rest) => ("Starting", id :: rest)
  | some (.finishing id rest) => ("Finishing", id :: rest)

private def snapshot (r : Replay) (_ : Unit) : Json :=
  let (name, pending) := phase r
  let seen := (r.discovery.found.mergeSort (· ≤ ·)).map number
  Json.mkObj [("phase", tag name), ("discovered", Json.mkObj [("#set", toJson seen)]),
    ("scanned", number r.scanned), ("pending", toJson (pending.map number)),
    ("reported", toJson (r.reported.map number)), ("stops", number r.stops),
    ("lateChecks", number r.late), ("interrupted", toJson r.cancelled),
    ("failed", toJson r.failed), ("failedId", number (r.failedId.getD 0))]

private def protocol : Protocol Replay Cmd Unit :=
  { name := "OrderedDrain", stem := "ordered_drain", start := {}, accepted := (),
    commands := [.discover 1, .discover 2, .discover 3, .eof, .stop true, .stop false,
      .fail, .load, .ack, .late 0, .late 1], dispatch, snapshot,
    step := fun s e => (move s e).map fun next => (next, ()) }

private def schedule (required : List Cmd) (h : TransitionTrace.History Replay Cmd) : Bool :=
  if !required.isEmpty then h.accepted == required
  else h.inputs.length == 24 || (h.inputs.length < 24 && h.finalState.queue == some (.ready [])
    && h.finalState.late == h.finalState.stops)

def check (dir : System.FilePath) : IO UInt32 := do
  let both : List Cmd := [.discover 1, .discover 3]
  let report : List Cmd := [.load, .ack, .ack]
  let histories ← IO.ofExcept (← protocol.checkFiles dir [
    ("partialStopStep_0", [.discover 1, .discover 2, .stop true, .late 0] ++ report),
    ("repeatedIndexedStopStep_0", both ++ [.eof, .stop false, .stop true, .late 0, .late 1] ++
      report ++ report),
    ("indexedFailureStep_0", both ++ [.eof, .fail] ++ report),
    ("trailingFailureStep_0", both ++ [.fail] ++ report ++ report)] schedule)
  let count := (histories.map (·.inputs.length)).sum
  IO.println s!"checked {histories.length} ordered drain histories, {count} transitions"
  return 0

end HoiminOracle.CandidateDispatch.Drain.ITF
