import HoiminOracle.WorkerSettlementRecoveryInterruptJournals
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

-- Keep the entire state as the graph key. Equal visible diagnostics
-- can resume differently when one still has a saved failure.
def table (capacity : Nat) : Except String Json := do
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
  return Json.mkObj [("ordinary", toJson roots), ("delivery", toJson roots.length), ("nodes", .arr nodes)]

end HoiminOracle.WorkerSettlement.Recovery.Interrupt.Graph
