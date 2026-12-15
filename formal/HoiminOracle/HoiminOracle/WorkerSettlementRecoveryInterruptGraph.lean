import HoiminOracle.WorkerSettlementRecoveryInterruptJournals
import HoiminOracle.WorkerSettlementRecoveryInterruptPeak
import Lean.Data.Json

namespace HoiminOracle.WorkerSettlement.Recovery.Interrupt.Graph
open Lean (Json toJson)

private def source : Source → String
  | .original => "original"
  | .replacement => "replacement"
  | .delivery => "delivery"
  | .verification => "verification"

private def stage : Stage → Json
  | .drain n r => Json.mkObj [("drain", toJson (n+1, r))]
  | .notice why .. => Json.mkObj [("notice", toJson (source why))]
  | .verify .. => .str "verify"
  | .diskDrain .. => .str "disk_drain"
  | .diskFinal .. => .str "disk_final"
  | .cleanup _ => .str "cleanup"

private def events : List (String × Event) :=
  [("ack", .reply .ack), ("fail", .reply .fail), ("delivery", .reply .delivery),
   ("cancel", .stop .cancel), ("deadline", .stop .deadline), ("disk", .stop .disk)]

-- Use the actual witnesses from the maximum-length proof. Repeating
-- both loops in a single execution also checks failure payload updates.
private def peaks (session : Bool) (capacity : Nat) : Except String Json := do
  let mut rows := #[]
  if capacity > 0 then
    for disk in [false, true] do
      for (r,d) in [(0,0), (2,0), (0,2), (3,4)] do
        let es := prefixEvents disk capacity r d
        let tail := suffixEvents session
        let expected := capacity + (if session then 5 else 4) + (if disk then 1 else 0) + r + d
        let s := initial .effect capacity
        unless run s es == some { stage := .cleanup false, disk } &&
            tally extra s es == r+d &&
            Late.execute session (.cleanup false) none tail == some (.done, none) &&
            replies es + (Late.replies tail).length == expected do
          throw "invalid recovery bound witness"
        let mut before := #[]
        for event in es do
          let some (name, _) := events.find? (fun pair => pair.2 == event)
            | throw "unrecognized recovery event"
          before := before.push name
        let after := (Late.replies tail).map fun e => match e with
          | .ack => "ack" | .fail => "fail" | .delivery => "delivery" | .defer => "defer"
        rows := rows.push (Json.mkObj [("before", toJson before), ("after", toJson after),
          ("expected", toJson expected)])
  return .arr rows

-- Keep the entire state as the graph key. Equal visible diagnostics
-- can resume differently when one still has a saved failure.
def table (session : Bool) (capacity : Nat) : Except String Json := do
  let roots := List.range (capacity+1)
  let mut states := (roots.map (initial .effect)).toArray.push (initial .delivery 0)
  let mut nodes := #[]
  -- At most 4 flag combinations for each constructor payload.
  for i in [:4 * (4 * capacity + 38)] do
    let some s := states[i]? | break
    let mut edges := #[]
    for (name, e) in events do
      let some t := step s e | continue
      let target := states.idxOf t
      if target == states.size then states := states.push t
      edges := edges.push (Json.arr #[toJson name, toJson target, toJson (accepted s e),
        toJson (retains s e)])
    unless edges.isEmpty == (s.stage == .cleanup s.stage.broken) do
      throw "invalid interrupt boundary"
    nodes := nodes.push (Json.mkObj [("stage", stage s.stage), ("exit", toJson s.exitCode),
      ("disk", toJson s.disk), ("broken", toJson s.stage.broken), ("edges", .arr edges)])
  unless states.size == nodes.size do throw "incomplete interrupt graph"
  return Json.mkObj [("peaks", ← peaks session capacity),
    ("ordinary", toJson roots), ("delivery", toJson roots.length), ("nodes", .arr nodes)]

end HoiminOracle.WorkerSettlement.Recovery.Interrupt.Graph
