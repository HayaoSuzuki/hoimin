import HoiminOracle.WorkerSettlementRecoveryJournals
import Lean.Data.Json

namespace HoiminOracle.WorkerSettlement.Recovery.Graph
open Lean (Json toJson)

private def issue : Issue → String
  | .failed => "failed"
  | .deferred => "deferred"

private def stage : Mode → Json
  | .drain n reissued => Json.mkObj [("drain", toJson (n+1, reissued))]
  | .diagnostic reason => Json.mkObj [("diagnostic", .str (match reason with
      | .original => "original" | .replacement => "replacement" | .delivery => "delivery"))]
  | .cleanup broken => Json.mkObj [("cleanup", toJson broken)]
  | .cleanupDiagnostic broken why => Json.mkObj [("cleanup_diagnostic", toJson (broken, issue why))]
  | .report why => Json.mkObj [("report", .str ((why.map issue).getD "clean"))]
  | .closeSession => .str "close_session"
  | .done => .str "done"

private def command : Input → String
  | .ack => "ack"
  | .fail => "fail"
  | .delivery => "delivery"
  | .defer => "defer"

-- Share the control graph across the plan's recovery paths. The third
-- edge field advances the journal cursor on that path (see simulation).
def table (session : Bool) (capacity : Nat) : Except String Json := do
  let roots := List.range (capacity+1)
  let mut states := (roots.map (initial .effect)).toArray.push (initial .delivery 0)
  let mut nodes := #[]
  -- At most two drain modes per positive length and fourteen final modes.
  for i in [:2*capacity+14] do
    let some m := states[i]? | break
    let mut edges := #[]
    for e in [Input.ack, .fail, .delivery, .defer] do
      let some t := step session m e | continue
      let target := states.idxOf t
      if target == states.size then states := states.push t
      edges := edges.push (Json.arr #[.str (command e), toJson target, toJson (consumed m e)])
    unless edges.isEmpty == (m == .done) do throw "invalid recovery termination"
    nodes := nodes.push (Json.mkObj [("stage", stage m), ("edges", .arr edges)])
  unless states.size == nodes.size do throw "incomplete recovery graph"
  return Json.mkObj [("ordinary", toJson roots), ("delivery", toJson roots.length), ("nodes", .arr nodes)]

end HoiminOracle.WorkerSettlement.Recovery.Graph
