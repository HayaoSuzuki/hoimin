import HoiminOracle.WorkerSettlementRecoveryInterruptPolicy
import HoiminOracle.WorkerSettlementRecoveryInterruptPeak
import HoiminOracle.WorkerSettlementRecoveryInterruptAdmissionBound
import HoiminOracle.WorkerSettlementRecoveryInterruptAdmissionEvidence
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

private def row (session disk broken : Bool) (s : State) (es : List Event)
    (tail : List Late.Event) (expected : Nat) : Except String Json := do
  let prior := if disk then some 0 else none
  unless run s es == some { stage := .cleanup broken, disk } &&
      Late.execute session (.cleanup broken) prior tail == some (.done, prior) &&
      replies es + (Late.replies tail).length == expected do
    throw "invalid recovery bound witness"
  let mut before := #[]
  for event in es do
    let some (name, _) := events.find? (fun pair => pair.2 == event)
      | throw "unrecognized recovery event"
    before := before.push name
  let after := (Late.replies tail).map fun e => match e with
    | .ack => "ack" | .fail => "fail" | .delivery => "delivery" | .defer => "defer"
  return Json.mkObj [("before", toJson before), ("after", toJson after), ("expected", toJson expected)]

-- Use the actual witnesses from the maximum-length proofs. Repeating
-- both loops in a single execution also checks failure payload updates.
private def peaks (session : Bool) (capacity : Nat) : Except String Json := do
  let mut rows := #[]
  if capacity > 0 then
    let s := initial .effect capacity
    let base := capacity + (if session then 5 else 4)
    for disk in [false, true] do
      for (r,d) in [(0,0), (2,0), (0,2), (3,4)] do
        let es := prefixEvents disk capacity r d
        unless tally extra s es == r+d do throw "wrong retry or interruption count"
        rows := rows.push (← row session disk false s es (suffixEvents session)
          (base + (if disk then 1 else 0) + r + d))
    unless Policy.accepts s (Policy.worst capacity) do throw "illegal disk stop"
    rows := rows.push (← row session true false s (Policy.worst capacity)
      (Policy.suffixEvents session) (base + 2))
  return .arr rows

private def identity : Admission.Error → String × String
  | .ownedProjection text => ("workspace.size.exceeded", text)
  | .reserveProjection text => ("filesystem.reserve.reached", text)
  | .ordinary text => ("recovery.fixture", text)

-- Repeated monitor stops interrupt the pending notice. Each verification
-- can then fail with a fresh or a repeated (code, message) pair.
private def refusal (owned : Bool) : Except String Json := do
  let primary : Admission.Error := if owned then .ownedProjection "refused"
    else .reserveProjection "refused"
  let mut current := HoiminOracle.ProjectedDiskStop.record primary none
  let mut checks := #[]
  let mut control := Admission.start 0
  for failure in [primary, .ownedProjection "changed", .reserveProjection "changed",
      .ordinary "changed", .ownedProjection "changed", primary, .ordinary "later"] do
    let some verified := step control (.stop .disk) | throw "missing verification"
    unless verified.stage == .verify false none do throw "unexpected disk diagnostic"
    let some diagnostic := step verified (.reply .fail) | throw "missing diagnostic"
    unless diagnostic.stage == .notice .verification false none do throw "wrong diagnostic"
    control := diagnostic
    current := Admission.collect current [.monitor (.measured 4096 1), .failure failure]
    let some report := current | throw "missing admission primary"
    unless report.primary == .projected primary do throw "replaced admission primary"
    checks := checks.push (Json.arr #[toJson (identity failure),
      toJson (report.secondary.map identity)])
  return Json.mkObj [("primary", toJson (identity primary)), ("checks", .arr checks)]

private def admissionPeak (session : Bool) (capacity : Nat) : Except String Json := do
  let start := Admission.start capacity
  let peak := Admission.worst capacity
  unless Admission.dispatch none false start (Admission.polls capacity) ==
      some ({ stage := .cleanup false, disk := true }, peak) do
    throw "invalid admission dispatch"
  row session true false start peak (Policy.suffixEvents session)
    (capacity + (if session then 5 else 4) + 1)

-- Keep the entire state as the graph key. Equal visible diagnostics
-- can resume differently when one still has a saved failure.
def table (session : Bool) (capacity : Nat) : Except String Json := do
  let roots := List.range (capacity+1)
  let mut states := (roots.map (initial .effect)).toArray.push (initial .delivery 0)
  let admission := roots.map (fun n => states.size + n)
  states := states ++ (roots.map Admission.start).toArray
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
  let deliveryPeak ← row session true true (initial .delivery 0) (Policy.worst 0) Policy.deliveryTail 5
  return Json.mkObj [("peaks", ← peaks session capacity), ("delivery_peak", deliveryPeak),
    ("admission", toJson admission), ("admission_peak", ← admissionPeak session capacity),
    ("refusals", Json.arr #[← refusal true, ← refusal false]),
    ("ordinary", toJson roots), ("delivery", toJson roots.length), ("nodes", .arr nodes)]

end HoiminOracle.WorkerSettlement.Recovery.Interrupt.Graph
